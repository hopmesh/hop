package hop

import (
	"bytes"
	"testing"
)

func TestContactCodeAndIdentityEvent(t *testing.T) {
	alice, err := New()
	if err != nil {
		t.Fatal(err)
	}
	defer alice.Close()
	bob, err := New()
	if err != nil {
		t.Fatal(err)
	}
	defer bob.Close()
	code, err := alice.ContactCode()
	if err != nil {
		t.Fatal(err)
	}
	address, err := bob.LearnContactCode(code)
	if err != nil {
		t.Fatal(err)
	}
	if toB58(address) != alice.Address() {
		t.Fatal("wrong v2 address")
	}
	routing, err := bob.ResolveAddress(address)
	if err != nil || !bytes.Equal(routing, alice.LegacyAddress()) {
		t.Fatalf("wrong routing address: %v", err)
	}
	events, err := bob.PollIdentityEvents()
	if err != nil || len(events) != 1 {
		t.Fatalf("events: %v %v", events, err)
	}
	if events[0].Kind != "moved" || !bytes.Equal(events[0].NewAddress, address) {
		t.Fatal("wrong event")
	}
	accepted, err := bob.AcceptIdentityEvent(events[0].ID)
	if err != nil || !accepted {
		t.Fatalf("accept: %v", err)
	}
}
