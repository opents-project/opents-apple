use std::sync::{Arc, Mutex};
use tokio::sync::{oneshot, watch};
use tokio::time::{Duration, Instant};

#[derive(uniffi::Record)]
pub struct ReconnectStatus {
    pub offline: bool,
    pub elapsed_seconds: u64,
    pub retry_in_seconds: u32,
}

#[derive(Clone)]
pub(crate) struct Recovery {
    path: watch::Sender<bool>,
    timing: Arc<Mutex<Option<(Instant, Option<Instant>)>>>,
}

impl Recovery {
    pub fn new() -> (Self, watch::Receiver<bool>) {
        // A client without a platform monitor retains normal timed retries.
        let (path, events) = watch::channel(true);
        (
            Self {
                path,
                timing: Default::default(),
            },
            events,
        )
    }

    pub fn changed(&self, available: bool) {
        self.path.send_replace(available);
    }

    pub fn status(&self) -> Option<ReconnectStatus> {
        let (start, next) = (*self.timing.lock().unwrap())?;
        let offline = !*self.path.borrow();
        let remaining = next
            .map(|t| t.saturating_duration_since(Instant::now()))
            .unwrap_or_default();
        Some(ReconnectStatus {
            offline,
            elapsed_seconds: start.elapsed().as_secs(),
            retry_in_seconds: if offline {
                0
            } else {
                remaining.as_secs() as u32 + u32::from(remaining.subsec_nanos() != 0)
            },
        })
    }

    pub fn clear(&self) {
        *self.timing.lock().unwrap() = None;
    }

    pub async fn wait(
        &self,
        closed: &mut oneshot::Receiver<()>,
        path: &mut watch::Receiver<bool>,
        delay: Duration,
    ) -> bool {
        let now = Instant::now();
        let deadline = now + delay;
        self.timing.lock().unwrap().get_or_insert((now, None)).1 = Some(deadline);
        loop {
            let online = *path.borrow();
            tokio::select! {
                biased;
                _ = &mut *closed => { self.clear(); return false; },
                change = path.changed() => {
                    if change.is_err() { self.clear(); return false; }
                    if *path.borrow() { break; }
                },
                _ = tokio::time::sleep_until(deadline), if online => break,
            }
        }
        if let Some(t) = self.timing.lock().unwrap().as_mut() {
            t.1 = None;
        }
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test(start_paused = true)]
    async fn offline_skips_deadline_and_resume_wakes_immediately() {
        let (r, mut path) = Recovery::new();
        let (_tx, mut stop) = oneshot::channel();
        let observe = async {
            tokio::time::sleep(Duration::from_millis(2100)).await;
            assert_eq!(r.status().unwrap().retry_in_seconds, 13);
            r.changed(false);
            tokio::time::sleep(Duration::from_secs(120)).await;
            let status = r.status().unwrap();
            assert!(status.offline);
            assert_eq!(status.elapsed_seconds, 122);
            r.changed(true);
        };
        let (ok, _) = tokio::join!(
            r.wait(&mut stop, &mut path, Duration::from_secs(15)),
            observe
        );
        assert!(ok);
        assert_eq!(r.status().unwrap().retry_in_seconds, 0);
        r.clear();
        assert!(r.status().is_none());
    }

    #[tokio::test(start_paused = true)]
    async fn switch_skips_backoff_and_cancel_wins_offline() {
        let (r, mut path) = Recovery::new();
        let (tx, mut stop) = oneshot::channel();
        let start = Instant::now();
        r.changed(true);
        assert!(r.wait(&mut stop, &mut path, Duration::from_secs(15)).await);
        assert_eq!(start.elapsed(), Duration::ZERO);
        r.changed(false);
        tx.send(()).unwrap();
        assert!(!r.wait(&mut stop, &mut path, Duration::from_secs(15)).await);
        assert!(r.status().is_none());
    }
}
