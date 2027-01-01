//! Answer snapshots belong to the transcript, not the compactable model history.
use super::{TranscriptItem, UsageTotal};
use unum_proto::client::UsageCall;

// Scan backwards only to the latest snapshot. A stopped stream or tool
// preamble has no totals of its own; it must never reset earlier answers.
// Older builds may have stored call measurements but no snapshot yet.
pub(super) fn restore(total: &mut UsageTotal, items: &[TranscriptItem]) -> bool {
    for item in items.iter().rev() {
        let TranscriptItem::Assistant { usage_total, usage_calls, .. } = item else { continue };
        if let Some(snapshot) = usage_total {
            merge(total, snapshot);
            return true;
        }
        if usage_calls.is_empty() {
            total.partial = true;
        } else {
            add(total, usage_calls);
        }
    }
    false
}

fn merge(total: &mut UsageTotal, other: &UsageTotal) {
    for (sum, value) in [
        (&mut total.input, other.input),
        (&mut total.output, other.output),
        (&mut total.cache_read, other.cache_read),
        (&mut total.cache_creation, other.cache_creation),
        (&mut total.reasoning, other.reasoning),
    ] {
        if total.responses > 0 && sum.is_some() != value.is_some() {
            total.partial = true;
        }
        if let Some(n) = value {
            *sum = Some(sum.unwrap_or_default().saturating_add(n));
        }
    }
    total.responses = total.responses.saturating_add(other.responses);
    total.paired_input = total.paired_input.saturating_add(other.paired_input);
    total.paired_read = total.paired_read.saturating_add(other.paired_read);
    total.partial |= other.partial;
}

pub(super) fn add(total: &mut UsageTotal, calls: &[UsageCall]) {
    for (index, call) in calls.iter().enumerate() {
        let pair = call.input.zip(call.cache_read).filter(|(input, read)| *input > 0 && read <= input);
        let (paired_input, paired_read) = pair.unwrap_or_default();
        merge(
            total,
            &UsageTotal {
                responses: usize::from(index == 0),
                input: call.input,
                output: call.output,
                cache_read: call.cache_read,
                cache_creation: call.cache_creation,
                reasoning: call.reasoning,
                paired_input,
                paired_read,
                partial: call.input.is_none()
                    || call.output.is_none()
                    || matches!((call.input, call.cache_read), (Some(n), Some(r)) if r > n),
            },
        );
    }
}
