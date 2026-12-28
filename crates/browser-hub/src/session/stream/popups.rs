//! Owner-only popup suggestions. The untrusted page provides a URL, never
//! a navigation grant. The link itself stays inside the hub and is bound to
//! the source document, the active sealed stream and one explicit decision.
use super::*;

pub(super) struct Offer {
    id: Uuid,
    source: String,
    loader: String,
    url: String,
    created: Instant,
}

const OFFER_TTL: Duration = Duration::from_secs(120);

impl Offer {
    fn current(&self, origin: &str, loader: &str) -> bool {
        self.source == origin && self.loader == loader && self.created.elapsed() < OFFER_TTL
    }
}

impl Session {
    async fn popup_notice(&self, live: &Live, id: Option<Uuid>, origin: String) -> Result<()> {
        live.channel.send(&StreamEvent::Popup { seq: live.channel.next(), id, origin }, &[]).await
    }

    pub(super) async fn push_popups(&self, live: &Live) -> Result<()> {
        loop {
            tokio::time::sleep(Duration::from_millis(400)).await;
            let Ok(_busy) = self.busy.try_lock() else { continue };
            if self.dialog().is_some() {
                continue;
            }
            let Ok(source) = self.owner_origin().await else { continue };
            let Ok(loader) = self.frame_value("loaderId").await else { continue };
            let stale = {
                let mut pending = live.popup.lock().unwrap();
                if pending.as_ref().is_some_and(|x| x.current(&source, &loader)) {
                    continue;
                }
                pending.take().is_some()
            };
            if stale {
                self.popup_notice(live, None, String::new()).await?;
            }
            if source.is_empty() || loader.is_empty() {
                continue;
            }
            let Ok(Value::String(url)) = self.shared.cdp.eval("window.__unumNextPopup?.() ?? null").await
            else {
                continue;
            };
            if url.len() > 2048
                || owner_address(&url).is_err()
                || self.frame_value("loaderId").await.ok().as_ref() != Some(&loader)
            {
                continue;
            }
            let Some(origin) = super::super::origin_of(&url) else { continue };
            let id = Uuid::new_v4();
            *live.popup.lock().unwrap() = Some(Offer { id, source, loader, url, created: Instant::now() });
            self.popup_notice(live, Some(id), origin).await?;
        }
    }

    pub(super) async fn answer_popup(&self, live: &Live, source: &str, id: Uuid, open: bool) -> Result<()> {
        let offer = {
            let mut pending = live.popup.lock().unwrap();
            if !pending.as_ref().is_some_and(|x| x.id == id && x.source == source) {
                return Ok(());
            }
            pending.take().context("popup unavailable")?
        };
        self.popup_notice(live, None, String::new()).await?;
        if !open {
            return Ok(());
        }
        self.remember_typed(live, true).await;
        if (self.owner_origin().await.ok().as_deref() != Some(source)
            || !offer.current(source, &self.frame_value("loaderId").await.unwrap_or_default())
            || self.navigate(&offer.url).await.is_err())
            && self.dialog().is_none()
        {
            live.channel.send(&StreamEvent::NavigationFailed { seq: live.channel.next() }, &[]).await?;
        }
        Ok(())
    }
}

#[test]
fn offer_is_bound_to_one_document_for_two_minutes() {
    let mut offer = Offer {
        id: Uuid::new_v4(),
        source: "https://source.test".into(),
        loader: "first".into(),
        url: "https://destination.test/next".into(),
        created: Instant::now(),
    };
    assert!(offer.current("https://source.test", "first"));
    assert!(!offer.current("https://other.test", "first"));
    assert!(!offer.current("https://source.test", "second"));
    offer.created -= Duration::from_secs(120);
    assert!(!offer.current("https://source.test", "first"));
}
