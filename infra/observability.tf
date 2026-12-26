# Observability + log retention for the relay fleet (docs/audits/GAP-ANALYSIS.md F-16, F-24).
#
# Monitoring and Logging API enablement is a bootstrap invariant. The ALERT_EMAIL repository secret
# reaches this root as TF_VAR_alert_email and provisions alerting before the fleet is enabled. The log
# bucket persists when the fleet is disabled.

# ---- F-16: stop the relay netlog metadata from persisting 30 days in _Default ---------------------
#
# hop-relayd mirrors every netlog line to stderr (so it lands in Cloud Logging), including device
# address prefixes, ingest/handoff destinations + region, and spool mailbox-tag prefixes, exactly the
# "pseudonymous address → coarse location + activity timeline" DESIGN §33 calls the most sensitive
# dataset and claims is ephemeral/on-device only. Route the relay services' logs to a dedicated
# short-retention bucket instead of the 30-day _Default, so at-rest persistence is minimized without
# killing the live debugging stream (serve_log_stream is a separate, in-memory ring).
resource "google_logging_project_bucket_config" "relay_short" {
  count          = 1
  project        = var.project_id
  location       = "global"
  bucket_id      = "relay-short-retention"
  retention_days = 3
  description    = "Short-retention sink for relay logs (F-16): minimizes at-rest metadata exposure."
}

resource "google_logging_project_sink" "relay" {
  count                  = var.relays_enabled ? 1 : 0
  name                   = "relay-to-short-retention"
  project                = var.project_id
  destination            = "logging.googleapis.com/projects/${var.project_id}/locations/global/buckets/${google_logging_project_bucket_config.relay_short[0].bucket_id}"
  filter                 = "resource.type=\"cloud_run_revision\" AND resource.labels.service_name:\"relay\""
  unique_writer_identity = true
}

# Keep the relay logs OUT of the 30-day _Default bucket (they now live in the short bucket above).
resource "google_logging_project_exclusion" "relay_from_default" {
  count       = var.relays_enabled ? 1 : 0
  name        = "exclude-relay-from-default"
  project     = var.project_id
  description = "F-16: relay logs are routed to the short-retention bucket; don't also keep them 30d in _Default."
  filter      = "resource.type=\"cloud_run_revision\" AND resource.labels.service_name:\"relay\""
}

# ---- F-24: alerting on the failure modes that are currently invisible ------------------------------
#
# There is otherwise no alert on region crash-loops/OOM, Firestore quota/IAM failures that silently
# kill handoff/presence/§39-P5 delivery (all just eprintln'd "... FAILED"), or the known 429/wake-churn.
variable "alert_email" {
  description = "Email to receive relay fleet alerts (F-24). Empty disables the channel + alerts."
  type        = string
  default     = ""
  sensitive   = true
}

resource "google_monitoring_notification_channel" "email" {
  count        = var.alert_email != "" ? 1 : 0
  project      = var.project_id
  display_name = "Hop relay alerts"
  type         = "email"
  labels = {
    email_address = var.alert_email
  }
}

# Log-based metric counting the relay's own "FAILED" lines (handoff FAILED / spool FAILED / etc).
resource "google_logging_metric" "relay_failed" {
  count   = (var.relays_enabled || var.alert_email != "") ? 1 : 0
  project = var.project_id
  name    = "relay_failed_ops"
  filter  = "resource.type=\"cloud_run_revision\" AND resource.labels.service_name:\"relay\" AND textPayload:\"FAILED\""
  metric_descriptor {
    metric_kind = "DELTA"
    value_type  = "INT64"
    unit        = "1"
  }
}

resource "google_monitoring_alert_policy" "relay_failed" {
  count        = var.alert_email != "" ? 1 : 0
  project      = var.project_id
  display_name = "Relay FAILED ops (handoff/spool/presence)"
  combiner     = "OR"
  conditions {
    display_name = "relay_failed_ops > 0"
    condition_threshold {
      filter          = "metric.type=\"logging.googleapis.com/user/${google_logging_metric.relay_failed[0].name}\" AND resource.type=\"cloud_run_revision\""
      comparison      = "COMPARISON_GT"
      threshold_value = 0
      duration        = "300s"
      aggregations {
        alignment_period   = "300s"
        per_series_aligner = "ALIGN_DELTA"
      }
    }
  }
  notification_channels = [google_monitoring_notification_channel.email[0].id]
}

# Cloud Run 5xx responses across relay services.
resource "google_monitoring_alert_policy" "relay_5xx" {
  count        = var.alert_email != "" ? 1 : 0
  project      = var.project_id
  display_name = "Relay Cloud Run 5xx"
  combiner     = "OR"
  conditions {
    display_name = "request_count 5xx"
    condition_threshold {
      filter          = "resource.type=\"cloud_run_revision\" AND resource.labels.service_name=monitoring.regex.full_match(\"hop-relay-.*\") AND metric.type=\"run.googleapis.com/request_count\" AND metric.labels.response_code_class=\"5xx\""
      comparison      = "COMPARISON_GT"
      threshold_value = 20
      duration        = "0s"
      aggregations {
        alignment_period     = "300s"
        per_series_aligner   = "ALIGN_DELTA"
        cross_series_reducer = "REDUCE_SUM"
        group_by_fields      = ["resource.labels.service_name"]
      }
    }
  }
  notification_channels = [google_monitoring_notification_channel.email[0].id]
}

# Connections Cloud Run refused. A 429 here comes from Cloud Run, not from the relay: with one instance
# per region there was no instance able to take the request. The count is small even in a full outage,
# because only the few clients that retry are counted: 5 to 12 in ten minutes in each of the eight
# outages of 2026-12-22 and 23. The fix is never a second instance (docs/runbooks/quota-and-429.md).
resource "google_monitoring_alert_policy" "relay_429" {
  count        = var.alert_email != "" ? 1 : 0
  project      = var.project_id
  display_name = "Relay refused connections (429)"
  combiner     = "OR"
  conditions {
    display_name = "request_count 429 > 3 in 10m"
    condition_threshold {
      filter          = "resource.type=\"cloud_run_revision\" AND resource.labels.service_name=monitoring.regex.full_match(\"hop-relay-.*\") AND metric.type=\"run.googleapis.com/request_count\" AND metric.labels.response_code=\"429\""
      comparison      = "COMPARISON_GT"
      threshold_value = 3
      duration        = "0s"
      aggregations {
        alignment_period     = "600s"
        per_series_aligner   = "ALIGN_DELTA"
        cross_series_reducer = "REDUCE_SUM"
        group_by_fields      = ["resource.labels.service_name"]
      }
    }
  }
  # A new revision starts with no 429 series, and an incident stays open while its data is missing.
  alert_strategy {
    auto_close = "1800s"
  }
  notification_channels = [google_monitoring_notification_channel.email[0].id]
}

# ---- The check from outside ------------------------------------------------------------------------
#
# Everything above reads the relay's own metrics and logs, so it is silent when a client cannot reach
# the relay at all: DNS, the certificate, the load balancer. This asks from outside, every 15 minutes
# from each of Cloud Monitoring's six places.
#
# It asks for /readyz and accepts only the body "ok". Do not change that to /healthz: while the relay
# backend is not live the load balancer sends this host to hop-example, which answers /healthz with the
# same 200 and the same "ok". hop-example has no /readyz of its own and answers it with a sentence, so
# only the relay passes, and only while its driver loop and its durable store are both ready. Cloud
# Monitoring can match a response body but not a response header, so it cannot read X-Hop-Service.
#
# The check and its policy exist only while relays are on. While they are off this host is served by
# hop-example, so every result would be a failure. Cloud Monitoring judges a policy on the newest
# results the moment it is switched on, so stored failures from the off time would email at every
# switch on, whatever the relay did. With no check there is nothing stored, and nothing asks
# hop-example every few minutes while it could otherwise be at zero. Right after a switch on the first
# results can still fail until the load balancer serves the relay. Then the email is true.
#
# What it wakes: with one region, nothing. While relays are on hop-example holds an open link to the
# relay (example.tf), so that instance is already running. With several regions each of the six places
# reaches the region nearest to it, so a region that nothing else is connected to is woken up to four
# times an hour by each place that reaches it. That is the price of asking the public address, and it
# is why the period and the number of checks are pinned by tools/infra-authority-guard.py.
#
# What it does not tell: if the six places stop reporting at all, no result is false and nobody is
# emailed. The drift check would show a check that is gone.
resource "google_monitoring_uptime_check_config" "relay" {
  count        = var.alert_email != "" && var.relays_enabled ? 1 : 0
  project      = var.project_id
  display_name = "Relay outside check"
  period       = "900s"
  timeout      = "30s"

  http_check {
    path         = "/readyz"
    port         = 443
    use_ssl      = true
    validate_ssl = true
  }

  monitored_resource {
    type = "uptime_url"
    labels = {
      project_id = var.project_id
      host       = var.domain
    }
  }

  content_matchers {
    content = "^ok$"
    matcher = "MATCHES_REGEX"
  }
}

# Two places must fail, so one bad network path does not send an email. Each place's newest result
# counts for 20 minutes, which is longer than the 15 minutes between its checks. To silence it without
# removing it, set enabled = false here: the deploy accepts that as a change in place, and refuses
# to delete either resource while relays are on.
resource "google_monitoring_alert_policy" "relay_outside" {
  count        = var.alert_email != "" && var.relays_enabled ? 1 : 0
  project      = var.project_id
  display_name = "Relay fails the outside check"
  combiner     = "OR"
  conditions {
    display_name = "two or more places got no ready answer"
    condition_threshold {
      filter          = "resource.type=\"uptime_url\" AND metric.type=\"monitoring.googleapis.com/uptime_check/check_passed\" AND metric.labels.check_id=\"${google_monitoring_uptime_check_config.relay[0].uptime_check_id}\""
      comparison      = "COMPARISON_GT"
      threshold_value = 1
      duration        = "60s"
      aggregations {
        alignment_period     = "1200s"
        per_series_aligner   = "ALIGN_NEXT_OLDER"
        cross_series_reducer = "REDUCE_COUNT_FALSE"
        group_by_fields      = ["resource.labels.host"]
      }
    }
  }
  notification_channels = [google_monitoring_notification_channel.email[0].id]
}

# ---- F-24 (cont.): the remaining silent failure modes ---------------------------------------------
#
# The two alerts above catch FAILED ops (Firestore/handoff/spool) and Cloud Run 5xx. Two more:
#   (a) a WEDGED driver loop: serve_healthz returns 503 when LAST_TICK is stale, the liveness probe
#       then RESTARTS the instance, but with one instance per region a wedged instance IS the region
#       until it recovers.
#   (b) a CRASH/RESTART loop: a panic (bad env, store/backbone init failure) makes the container
#       exit and Cloud Run restart it repeatedly. The startup banner just reprinted forever, unnoticed.
# The crash-loop alert below instruments (b). (a) is covered structurally: a wedged loop that keeps
# restarting shows up as (b), and one that stays down is restarted by the 503 liveness probe. NOTE
# (r6-01): a third mode, a "silent region" (log-absence), is deliberately NOT alerted on: under
# scale-to-zero an idle region legitimately emits no logs, so a log-absence alert false-pages every
# idle region (see the NOTE further down where that alert + its heartbeat metric were removed).

# Count the relay's own startup banner ("hop-relayd: address ...", printed once per process start) and
# panics. Under normal operation a region prints the banner once; several in a short window means the
# container keeps exiting and restarting (crash loop).
resource "google_logging_metric" "relay_restart" {
  count   = (var.relays_enabled || var.alert_email != "") ? 1 : 0
  project = var.project_id
  name    = "relay_restarts"
  filter  = "resource.type=\"cloud_run_revision\" AND resource.labels.service_name:\"relay\" AND (textPayload:\"hop-relayd: address\" OR textPayload:\"panicked at\")"
  metric_descriptor {
    metric_kind = "DELTA"
    value_type  = "INT64"
    unit        = "1"
  }
}

# Crash/restart-loop alert: more than a couple of process starts in 10 min is not normal steady state.
resource "google_monitoring_alert_policy" "relay_restart_loop" {
  count        = var.alert_email != "" ? 1 : 0
  project      = var.project_id
  display_name = "Relay crash/restart loop"
  combiner     = "OR"
  conditions {
    display_name = "relay_restarts > 3 in 10m"
    condition_threshold {
      filter          = "metric.type=\"logging.googleapis.com/user/${google_logging_metric.relay_restart[0].name}\" AND resource.type=\"cloud_run_revision\""
      comparison      = "COMPARISON_GT"
      threshold_value = 3
      duration        = "0s"
      aggregations {
        alignment_period   = "600s"
        per_series_aligner = "ALIGN_DELTA"
      }
    }
  }
  notification_channels = [google_monitoring_notification_channel.email[0].id]
}

# NOTE (infra-r5): a "silent region" alert (condition_absent on relay log lines) was removed here. It
# is fundamentally incompatible with the scale-to-zero deployment: an idle region runs ZERO instances
# and so emits ZERO logs, which is the NORMAL steady state, not a failure. condition_absent therefore
# pages on every scaled-to-zero region. A genuinely wedged instance (driver loop stalled but process
# up) is already handled without paging: LAST_TICK stops advancing, /healthz returns 503, and Cloud
# Run restarts the instance. The crash/restart-loop alert above covers a region that restarts
# repeatedly. There is no log-absence signal that distinguishes normal idle from wedged under
# scale-to-zero, so we do not alert on it.
