//! Wait for page text without keeping the tab from its owner.
use super::{Session, Target};
use anyhow::{Error, Result, bail, ensure};
use std::sync::atomic::Ordering;
use std::time::Duration;
use tokio::time::Instant;
use unum_proto::browser::PageView;

pub const WAIT_DEFAULT: Duration = Duration::from_secs(10);
const INTERVAL: Duration = Duration::from_millis(250);
/// For the final page view, which the caller gets even without a match.
const GRACE: Duration = Duration::from_secs(10);

/// Both conditions must hold in the same page view. Runs of whitespace,
/// including the line breaks between text nodes, count as one space.
pub struct WaitFor {
    text: Option<String>,
    gone: Option<String>,
    clear: bool,
}
impl WaitFor {
    pub fn new(text: Option<&str>, gone: Option<&str>) -> Result<Self> {
        Self::with_clear(text, gone, false)
    }
    pub fn with_clear(text: Option<&str>, gone: Option<&str>, clear: bool) -> Result<Self> {
        ensure!(text.is_some() || gone.is_some() || clear, "pass text, gone or clear");
        let (text, gone) = (text.map(normal), gone.map(normal));
        ensure!([&text, &gone].into_iter().flatten().all(|s| !s.is_empty()), "text and gone cannot be blank");
        Ok(Self { text, gone, clear })
    }
    fn matches(&self, page: &str) -> bool {
        let page = normal(page);
        self.text.as_ref().is_none_or(|t| page.contains(t))
            && self.gone.as_ref().is_none_or(|t| !page.contains(t))
    }
}
fn normal(s: &str) -> String {
    s.split_whitespace().collect::<Vec<_>>().join(" ")
}

enum Poll {
    Done(PageView, bool),
    Pending,
    /// Such as a document replaced during capture.
    Unreadable(Error),
}

impl Session {
    /// The current page and whether it matched before `timeout`. Each check
    /// takes the tab briefly, so the live viewer, a user taking control and
    /// closing all proceed in between; the latter two end the wait. Dropping
    /// the future stops it. The caller applies the server wait policy.
    pub async fn wait(&self, page: Target, wanted: WaitFor, timeout: Duration) -> Result<(PageView, bool)> {
        tokio::select! { biased;
            _ = self.interrupted(page.dialog_revision) => bail!("browser dialog interrupted wait"),
            result = self.wait_page(&page, &wanted, timeout) => result,
        }
    }
    async fn wait_page(
        &self,
        page: &Target,
        wanted: &WaitFor,
        timeout: Duration,
    ) -> Result<(PageView, bool)> {
        let Some(deadline) = Instant::now().checked_add(timeout) else { bail!("invalid wait duration") };
        let Some(final_deadline) = deadline.checked_add(GRACE) else { bail!("invalid wait duration") };
        loop {
            let last = Instant::now() >= deadline;
            let limit = if last { final_deadline } else { deadline };
            match tokio::time::timeout_at(limit, self.poll(page, wanted, last)).await {
                Ok(poll) => match poll? {
                    Poll::Done(view, matched) => return Ok((view, matched)),
                    Poll::Unreadable(e) if last && Instant::now() + INTERVAL >= limit => return Err(e),
                    Poll::Pending | Poll::Unreadable(_) => {}
                },
                Err(_) if last => bail!("the page could not be read"),
                Err(_) => continue,
            }
            tokio::select! {
                _ = self.wait_closed() => bail!("browser closed"),
                _ = tokio::time::sleep_until(limit.min(Instant::now() + INTERVAL)) => {}
            }
        }
    }

    async fn poll(&self, page: &Target, wanted: &WaitFor, last: bool) -> Result<Poll> {
        let _busy = self.agent_lock().await?;
        ensure!(!self.disconnected(), "browser closed");
        ensure!(
            self.shared.generation.load(Ordering::Acquire) == page.generation(),
            "the user had browser control; read the page again"
        );
        match self.frame_value("url").await {
            Ok(url) => ensure!(page.covers(&url), "page changed; access required"),
            Err(e) => return Ok(Poll::Unreadable(e)),
        }
        if !last {
            // No scope: waiting never lets the page navigate by itself.
            let view = match self.view(false).await {
                Ok(view) => view,
                Err(e) => return Ok(Poll::Unreadable(e)),
            };
            // Compare what the caller may see. A match on masked text or a
            // field value would confirm a guess.
            if !wanted.matches(&self.masked(view).text)
                || (wanted.clear && self.blockers_locked().await?.iter().any(|b| b.blocking))
            {
                return Ok(Poll::Pending);
            }
        }
        let _scope = self.scope([page.url()], None, false)?;
        match self.result().await {
            Ok(view) => {
                let matched = wanted.matches(&view.text)
                    && (!wanted.clear || !self.blockers_locked().await?.iter().any(|b| b.blocking));
                if !matched && !last {
                    return Ok(Poll::Pending);
                }
                self.record_action("wait");
                Ok(Poll::Done(view, matched))
            }
            Err(e) => Ok(Poll::Unreadable(e)),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn conditions_hold_together_and_ignore_line_breaks() -> Result<()> {
        let both = WaitFor::new(Some("Total  5"), Some("Loading"))?;
        assert!(both.matches("Usage\nTotal\n5\n"));
        assert!(!both.matches("Total 5\nLoading"));
        assert!(!both.matches("Total 0"));
        assert!(WaitFor::new(None, Some("Loading"))?.matches(""));
        assert!(!WaitFor::new(Some("total"), None)?.matches("Total"));
        for (text, gone) in [(None, None), (Some(" "), None), (Some("a"), Some("\n"))] {
            assert!(WaitFor::new(text, gone).is_err());
        }
        Ok(())
    }
}
