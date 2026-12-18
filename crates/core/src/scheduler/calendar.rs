//! Calendar rules run in wall time. Intervals advance on the UTC timeline.
use agent_proto::schedules::{Frequency::*, Trigger};
use anyhow::{Result, bail, ensure};
use chrono::{DateTime, Datelike, Duration, NaiveDate, NaiveTime, TimeZone};
use chrono_tz::Tz;

pub struct Calendar<'a> {
    rule: &'a Trigger,
    zone: Tz,
    start: NaiveDate,
    time: NaiveTime,
    end: Option<NaiveDate>,
}
impl<'a> Calendar<'a> {
    pub fn parse(rule: &'a Trigger) -> Result<Self> {
        let zone = rule.timezone.parse()?;
        let start = rule.date.parse::<NaiveDate>()?;
        let time = NaiveTime::parse_from_str(&rule.time, "%H:%M")?;
        let end = rule.until.as_deref().map(str::parse::<NaiveDate>).transpose()?;
        ensure!(
            (1970..=9998).contains(&start.year()) && end.is_none_or(|d| d >= start && d.year() <= 9998),
            "Invalid date range"
        );
        ensure!(rule.count.is_none_or(|n| (1..=1_000_000).contains(&n)), "Invalid occurrence count");
        if rule.frequency == Interval {
            ensure!(matches!(rule.minutes, Some(5..=525600)), "Interval must be 5–525600 minutes");
        }
        if rule.frequency == Weekly {
            ensure!(
                !rule.weekdays.is_empty() && rule.weekdays.iter().all(|d| (1..=7).contains(d)),
                "Select weekdays (1–7)"
            );
        }
        Ok(Self { rule, zone, start, time, end })
    }
    fn at(&self, date: NaiveDate) -> Result<i64> {
        let local = date.and_time(self.time);
        // A gap advances to the first valid minute; a fold runs only once.
        for n in 0..=1440 {
            if let Some(t) = self.zone.from_local_datetime(&(local + Duration::minutes(n))).earliest() {
                return Ok(t.timestamp());
            }
        }
        bail!("No valid time on this date")
    }
    fn date(&self, t: i64) -> Result<NaiveDate> {
        Ok(DateTime::from_timestamp(t, 0)
            .ok_or_else(|| anyhow::anyhow!("Invalid timestamp"))?
            .with_timezone(&self.zone)
            .date_naive())
    }
    pub fn next(&self, from: i64) -> Result<Option<i64>> {
        let first = self.at(self.start)?;
        if matches!(self.rule.frequency, Once | Interval) {
            let t = if self.rule.frequency == Once {
                if first < from {
                    return Ok(None);
                }
                first
            } else {
                let step = self.rule.minutes.unwrap() * 60;
                first + ((from - first).max(0) + step - 1) / step * step
            };
            return Ok(if self.end.is_some_and(|end| self.date(t).is_ok_and(|d| d > end)) {
                None
            } else {
                Some(t)
            });
        }
        let mut d = self.date(from)?.max(self.start);
        for _ in 0..=65 {
            if self.end.is_some_and(|end| d > end) || d.year() > 9998 {
                return Ok(None);
            }
            let following = d.succ_opt().unwrap();
            let matches = match self.rule.frequency {
                Daily => true,
                Weekly => self.rule.weekdays.contains(&d.weekday().number_from_monday()),
                Monthly => {
                    if self.rule.last_day {
                        following.day() == 1
                    } else {
                        d.day() == self.start.day()
                    }
                }
                _ => unreachable!(),
            };
            if matches {
                let t = self.at(d)?;
                if t >= from {
                    return Ok(Some(t));
                }
            }
            d = following;
        }
        bail!("No matching calendar date")
    }
    // Collapse outages without enqueueing a backlog. Counts include missed slots.
    pub fn due(&self, first: i64, now: i64, used: i64) -> Result<(i64, i64, Option<i64>)> {
        let remaining = self.rule.count.unwrap_or(i64::MAX) - used;
        ensure!(remaining > 0, "No occurrences remaining");
        let (mut last, mut n) = (first, 1);
        if let Some(minutes) = self.rule.minutes.filter(|_| self.rule.frequency == Interval) {
            let step = minutes * 60;
            let mut bound = now;
            if let Some(end) = self.end {
                let midnight = end.succ_opt().unwrap().and_hms_opt(0, 0, 0).unwrap();
                if let Some(t) = self.zone.from_local_datetime(&midnight).earliest() {
                    bound = bound.min(t.timestamp() - 1)
                }
            }
            n = ((bound - first) / step + 1).min(remaining);
            last = first + (n - 1) * step;
        }
        while n < remaining {
            match self.next(last + 1)? {
                Some(t) if t <= now => {
                    last = t;
                    n += 1
                }
                next => return Ok((last, n, next)),
            }
        }
        Ok((last, n, None))
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    fn rule() -> Trigger {
        serde_json::from_value(serde_json::json!({"frequency":"daily","date":"2026-03-08","time":"02:30","timezone":"America/New_York"})).unwrap()
    }
    fn ts(s: &str) -> i64 {
        DateTime::parse_from_rfc3339(s).unwrap().timestamp()
    }
    #[test]
    fn dst() {
        let mut r = rule();
        assert_eq!(Calendar::parse(&r).unwrap().next(0).unwrap(), Some(ts("2026-03-08T07:00:00Z")));
        r.date = "2026-11-01".into();
        r.time = "01:30".into();
        let c = Calendar::parse(&r).unwrap();
        let first = c.next(0).unwrap().unwrap();
        assert_eq!(first, ts("2026-11-01T05:30:00Z"));
        assert_eq!(c.next(first + 1).unwrap(), Some(first + 25 * 3600));
    }
    #[test]
    fn month_end() {
        let mut r = rule();
        r.frequency = Monthly;
        r.date = "2026-01-31".into();
        r.timezone = "UTC".into();
        let from = ts("2026-02-01T00:00:00Z");
        assert_eq!(Calendar::parse(&r).unwrap().next(from).unwrap(), Some(ts("2026-03-31T02:30:00Z")));
        r.last_day = true;
        assert_eq!(Calendar::parse(&r).unwrap().next(from).unwrap(), Some(ts("2026-02-28T02:30:00Z")));
    }
    #[test]
    fn missed() {
        let mut r = rule();
        r.frequency = Interval;
        r.minutes = Some(5);
        r.count = Some(10);
        let c = Calendar::parse(&r).unwrap();
        let t = c.next(0).unwrap().unwrap();
        assert_eq!(c.due(t, t + 86400, 2).unwrap(), (t + 2100, 8, None));
        assert_eq!(c.due(t, t + 605, 0).unwrap(), (t + 600, 3, Some(t + 900)));
    }
}
