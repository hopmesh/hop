use super::backbone::{takeover_step, ServingRegistry, Takeover};
use hop_store_firestore::ServingProcess;
use std::sync::Mutex;

#[derive(Default)]
struct Record {
    state: Mutex<Option<ServingProcess>>,
    reads: Mutex<usize>,
    writes: Mutex<usize>,
    read_error: bool,
    write_error: bool,
}

impl ServingRegistry for Record {
    fn serving(&self) -> Result<Option<ServingProcess>, String> {
        *self.reads.lock().unwrap() += 1;
        if self.read_error {
            return Err("read error".into());
        }
        Ok(self.state.lock().unwrap().clone())
    }

    fn claim_serving(&self, process: &ServingProcess) -> Result<(), String> {
        *self.writes.lock().unwrap() += 1;
        if self.write_error {
            return Err("write error".into());
        }
        *self.state.lock().unwrap() = Some(process.clone());
        Ok(())
    }
}

fn process(started_at_ms: u64, id: &str) -> ServingProcess {
    ServingProcess {
        started_at_ms,
        process: id.into(),
    }
}

#[test]
fn no_record_or_older_record_is_claimed() {
    let me = process(100, "me");
    for initial in [None, Some(process(99, "old"))] {
        let record = Record {
            state: Mutex::new(initial),
            ..Record::default()
        };
        assert_eq!(takeover_step(&record, &me, 100, 1), Ok(Takeover::Hold));
        assert_eq!(*record.state.lock().unwrap(), Some(me.clone()));
        assert_eq!(*record.writes.lock().unwrap(), 1);
    }
}

#[test]
fn lone_process_holds_its_own_record_repeatedly() {
    let me = process(100, "me");
    let record = Record {
        state: Mutex::new(Some(me.clone())),
        ..Record::default()
    };
    for _ in 0..10 {
        assert_eq!(takeover_step(&record, &me, 100, 1), Ok(Takeover::Hold));
    }
    assert_eq!(*record.writes.lock().unwrap(), 0);
}

#[test]
fn newer_record_causes_stand_down_and_ties_use_process_id() {
    let me = process(100, "m");
    for other in [process(101, "a"), process(100, "z")] {
        let record = Record {
            state: Mutex::new(Some(other)),
            ..Record::default()
        };
        assert_eq!(takeover_step(&record, &me, 100, 1), Ok(Takeover::StandDown));
        assert_eq!(*record.writes.lock().unwrap(), 0);
    }
    let record = Record {
        state: Mutex::new(Some(process(100, "a"))),
        ..Record::default()
    };
    assert_eq!(takeover_step(&record, &me, 100, 1), Ok(Takeover::Hold));
    assert_eq!(*record.state.lock().unwrap(), Some(me));
}

#[test]
fn implausibly_future_record_is_reclaimed() {
    let me = process(100, "me");
    let record = Record {
        state: Mutex::new(Some(process(60_101, "future"))),
        ..Record::default()
    };
    assert_eq!(takeover_step(&record, &me, 100, 1), Ok(Takeover::Hold));
    assert_eq!(*record.state.lock().unwrap(), Some(me.clone()));
    *record.state.lock().unwrap() = Some(process(60_100, "future"));
    assert_eq!(takeover_step(&record, &me, 100, 1), Ok(Takeover::StandDown));
}

#[test]
fn stale_record_after_clock_step_stops_blocking_when_clock_catches_up() {
    let record = Record {
        state: Mutex::new(Some(process(1_000, "dead"))),
        ..Record::default()
    };
    assert_eq!(
        takeover_step(&record, &process(900, "early"), 900, 1),
        Ok(Takeover::StandDown)
    );
    let later = process(1_001, "later");
    assert_eq!(takeover_step(&record, &later, 1_001, 1), Ok(Takeover::Hold));
    assert_eq!(*record.state.lock().unwrap(), Some(later.clone()));
    *record.state.lock().unwrap() = Some(process(61_002, "far-future"));
    assert_eq!(takeover_step(&record, &later, 1_001, 1), Ok(Takeover::Hold));
    assert_eq!(*record.state.lock().unwrap(), Some(later));
}

#[test]
fn registry_errors_do_not_request_shutdown() {
    let me = process(100, "me");
    let read_error = Record {
        read_error: true,
        ..Record::default()
    };
    assert!(takeover_step(&read_error, &me, 100, 1).is_err());
    assert_eq!(*read_error.writes.lock().unwrap(), 0);
    let write_error = Record {
        write_error: true,
        ..Record::default()
    };
    assert!(takeover_step(&write_error, &me, 100, 1).is_err());
    assert_eq!(*write_error.state.lock().unwrap(), None);
}

#[test]
fn replacement_claims_only_after_client_and_old_process_stands_down() {
    let older = process(100, "older");
    let newer = process(200, "newer");
    let record = Record::default();
    assert_eq!(takeover_step(&record, &older, 200, 1), Ok(Takeover::Hold));
    assert_eq!(takeover_step(&record, &newer, 200, 0), Ok(Takeover::Hold));
    assert_eq!(*record.reads.lock().unwrap(), 1);
    assert_eq!(*record.state.lock().unwrap(), Some(older.clone()));
    assert_eq!(takeover_step(&record, &older, 200, 1), Ok(Takeover::Hold));
    assert_eq!(takeover_step(&record, &newer, 200, 1), Ok(Takeover::Hold));
    assert_eq!(*record.state.lock().unwrap(), Some(newer));
    assert_eq!(
        takeover_step(&record, &older, 200, 1),
        Ok(Takeover::StandDown)
    );
}
