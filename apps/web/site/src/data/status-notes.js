// Incident notes shown on /status/. Newest first. Each entry is { at, text }:
// `at` is an ISO 8601 UTC time ('2027-01-31T14:05:00Z'), `text` is one plain sentence.
// Empty means the page shows no notes section at all.
// An agent may post what a check shows: which check, what it got, and when. A note that names a cause
// or says something is repaired waits for the owner.
export default [];
