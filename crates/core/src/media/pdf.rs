//! Synchronous PDF reads. Run on a blocking worker: the first read compiles
//! bundled PDFium once, then every document runs in a fresh Wasm instance.
use std::{num::NonZeroUsize, sync::LazyLock, time::Duration};

use anyhow::{Context, Result, ensure};
use image::{ExtendedColorType, ImageEncoder, codecs::png::PngEncoder};
use pdfium_wasm::{Error, Limits, Sandbox};
use unum_proto::client::{MAX_FILE_BYTES, MAX_IMAGE_BYTES};

const MAX_PAGES: usize = 8;
const MAX_TEXT_BYTES: usize = 256 * 1024;
const MAX_PAGE_CHARS: usize = 64_000;
const MAX_EDGE: u32 = 1536;

// No disk cache, host fonts, external binaries or network imports. Limit
// concurrent instances as well as the allocation budget inside each guest.
static PDFIUM: LazyLock<Result<Sandbox, Error>> =
    LazyLock::new(|| Sandbox::builder().max_open_documents(NonZeroUsize::new(2).unwrap()).build());

pub(super) struct Output {
    pub(super) text: String,
    /// Empty or exactly one PNG per entry in `pages`, in the same order.
    pub(super) images: Vec<Vec<u8>>,
    pub(super) pages: Vec<u32>,
}

fn select_pages(spec: Option<&str>, count: u32) -> Result<Vec<u32>> {
    ensure!(count > 0, "PDF has no pages");
    let Some(spec) = spec else {
        return Ok((1..=count.min(MAX_PAGES as u32)).collect());
    };
    ensure!(spec.len() <= 256, "PDF page selection is too long");
    let number = |s: &str| -> Result<u32> {
        let s = s.trim();
        ensure!(s.bytes().all(|b| b.is_ascii_digit()), "Expected PDF pages like 1,3-5");
        let n = s.parse().context("Expected PDF pages like 1,3-5")?;
        ensure!((1..=count).contains(&n), "PDF page must be in 1..={count}");
        Ok(n)
    };
    let mut selected = Vec::new();
    for part in spec.split(',') {
        let (start, end) = part.split_once('-').unwrap_or((part, part));
        let (start, end) = (number(start)?, number(end)?);
        ensure!(start <= end, "PDF page range is reversed");
        ensure!(end - start < MAX_PAGES as u32, "Select at most {MAX_PAGES} PDF pages");
        for n in start..=end {
            if !selected.contains(&n) {
                ensure!(selected.len() < MAX_PAGES, "Select at most {MAX_PAGES} PDF pages");
                selected.push(n);
            }
        }
    }
    Ok(selected)
}

pub(super) fn prepare(bytes: Vec<u8>, pages: Option<&str>, format: &str) -> Result<Output> {
    ensure!(matches!(format, "text" | "visual" | "auto"), "Expected text, visual or auto for PDF");
    ensure!(bytes.len() <= MAX_FILE_BYTES, "PDF exceeds file size limit");
    ensure!(bytes.starts_with(b"%PDF-"), "Invalid PDF header");
    let sandbox = PDFIUM.as_ref().map_err(|e| anyhow::anyhow!("PDF reader unavailable: {e}"))?;
    let mut doc = sandbox.open(
        &bytes,
        Limits {
            memory_bytes: 128 * 1024 * 1024,
            timeout: Duration::from_secs(20),
            call_timeout: Some(Duration::from_secs(5)),
            ..Default::default()
        },
    )?;
    drop(bytes);
    ensure!(!doc.is_encrypted()?, "Encrypted PDFs are not supported");
    let count = doc.page_count()?;
    let pages = select_pages(pages, count)?;
    let mut text = String::new();
    let mut render = format == "visual";
    if !render {
        for &n in &pages {
            let content = match doc.page_text(n - 1, MAX_PAGE_CHARS) {
                Ok(s) => s,
                Err(Error::Text { .. } | Error::TextTooLong { .. }) if format == "auto" => String::new(),
                Err(e) => return Err(e).with_context(|| format!("Cannot extract PDF page {n}")),
            };
            let content = content.trim();
            if content.is_empty() {
                render |= format == "auto";
                continue;
            }
            if !text.is_empty() {
                text.push_str("\n\n");
            }
            text.push_str(&format!("[Page {n} of {count}]\n"));
            ensure!(
                text.len() + content.len() <= MAX_TEXT_BYTES,
                "Too much PDF text; select fewer pages or use visual"
            );
            text.push_str(content);
        }
    }
    // Mixed scans and text: keep the useful text, but render the entire
    // selection so callers can always zip the PNGs with page numbers.
    let mut images = Vec::new();
    if render {
        let mut remaining = MAX_IMAGE_BYTES;
        for &n in &pages {
            let page = doc
                .render_page(n - 1, 144, MAX_EDGE)
                .with_context(|| format!("Cannot render PDF page {n}"))?;
            let mut png = Vec::new();
            PngEncoder::new(&mut png).write_image(
                &page.rgba,
                page.width,
                page.height,
                ExtendedColorType::Rgba8,
            )?;
            remaining =
                remaining.checked_sub(png.len()).context("PDF images too large; select fewer pages")?;
            images.push(png);
        }
    }
    Ok(Output { text, images, pages })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fmt::Write;

    #[test]
    fn bounded_one_based_selection() {
        assert_eq!(select_pages(None, 2).unwrap(), [1, 2]);
        assert_eq!(select_pages(None, u32::MAX).unwrap().len(), MAX_PAGES);
        assert_eq!(select_pages(Some(" 4, 1 - 3,2"), 4).unwrap(), [4, 1, 2, 3]);
        for bad in ["", "0", "1-", "1,,2", "3-2", "+1", "5", "1-2-3", "4294967296"] {
            assert!(select_pages(Some(bad), 4).is_err(), "{bad}");
        }
        assert!(select_pages(Some("1-4294967295"), u32::MAX).is_err());
        assert!(select_pages(Some("1-8,9"), 9).is_err());
        assert!(select_pages(None, 0).is_err());
    }

    // Two small pages with a shared font: native text and a solid black square.
    fn fixture() -> Vec<u8> {
        let mut pdf = String::from("%PDF-1.4\n");
        let mut offsets = Vec::new();
        let stream = |s: &str| format!("<< /Length {} >>\nstream\n{s}\nendstream", s.len());
        for obj in [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 /MediaBox [0 0 100 100] /Resources << /Font << /F1 5 0 R >> >> >>",
            "<< /Type /Page /Parent 2 0 R /Contents 6 0 R >>",
            "<< /Type /Page /Parent 2 0 R /Contents 7 0 R >>",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
            &stream("BT /F1 12 Tf 10 50 Td (Hello) Tj ET"),
            &stream("25 25 50 50 re f"),
        ] {
            offsets.push(pdf.len());
            writeln!(pdf, "{} 0 obj\n{obj}\nendobj", offsets.len()).unwrap();
        }
        let xref = pdf.len();
        pdf.push_str("xref\n0 8\n0000000000 65535 f \n");
        for offset in offsets {
            writeln!(pdf, "{offset:010} 00000 n ").unwrap();
        }
        writeln!(pdf, "trailer\n<< /Size 8 /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF").unwrap();
        pdf.into_bytes()
    }

    #[test]
    fn reads_text_and_renders_selected_pages() {
        for mode in ["auto", "text"] {
            let out = prepare(fixture(), Some("1"), mode).unwrap();
            assert_eq!(out.pages, [1]);
            assert!(out.text.contains("Hello"));
            assert!(out.images.is_empty());
        }
        let visual = prepare(fixture(), Some("2"), "visual").unwrap();
        assert!(visual.text.is_empty());
        assert_eq!(visual.pages, [2]);
        let img = image::load_from_memory_with_format(&visual.images[0], image::ImageFormat::Png)
            .unwrap()
            .into_rgba8();
        assert_eq!(img.dimensions(), (200, 200));
        assert_eq!(img.get_pixel(100, 100).0, [0, 0, 0, 255]);
        let mixed = prepare(fixture(), Some("2,1"), "auto").unwrap();
        assert_eq!(mixed.pages, [2, 1]);
        assert_eq!(mixed.images.len(), 2);
        assert_eq!(mixed.images[0], visual.images[0]);
        assert!(mixed.text.contains("Hello"));
        assert!(prepare(fixture(), Some("3"), "visual").is_err());
        assert!(prepare(fixture(), None, "unknown").is_err());
        assert!(prepare(b"%PDF-1.4\ninvalid".to_vec(), None, "text").is_err());
    }
}
