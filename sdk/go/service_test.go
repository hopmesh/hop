package hop

import (
	"errors"
	"runtime"
	"sync/atomic"
	"testing"
	"time"
)

// pair returns a connected server and client, and the server's contact code.
func pair(t *testing.T, serverOpts ...Option) (*Endpoint, *Endpoint, string) {
	t.Helper()
	server, err := New(append([]Option{WithTickMs(10)}, serverOpts...)...)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(server.Close)
	client, err := New(WithTickMs(10))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(client.Close)
	ConnectInProcess(server, client)
	code, err := server.ContactCode()
	if err != nil {
		t.Fatal(err)
	}
	return server, client, code
}

func want(t *testing.T, client *Endpoint, code, service string, status uint16, body string) {
	t.Helper()
	gotStatus, gotBody, err := client.RequestTimeout(code, service, "call", []byte(`{}`), 5*time.Second)
	if err != nil {
		t.Fatalf("%s: %v", service, err)
	}
	if gotStatus != status || string(gotBody) != body {
		t.Fatalf("%s: got %d %q, want %d %q", service, gotStatus, gotBody, status, body)
	}
}

func TestHandleReturnsTheReply(t *testing.T) {
	server, client, code := pair(t)
	server.Handle("json", func(*Request) (*Response, error) { return JSON(201, map[string]int{"left": 3}), nil })
	server.Handle("text", func(*Request) (*Response, error) { return Text(409, "no"), nil })
	server.Handle("bare", func(req *Request) (*Response, error) { return &Response{Body: req.Args}, nil })
	server.Handle("nothing", func(*Request) (*Response, error) { return nil, nil })
	want(t, client, code, "json", 201, `{"left":3}`)
	want(t, client, code, "text", 409, "no")
	want(t, client, code, "bare", 200, `{}`)
	want(t, client, code, "nothing", 204, "")
}

func TestHandlerCanCallRequest(t *testing.T) {
	server, client, code := pair(t)
	client.Handle("whoami", func(*Request) (*Response, error) { return Text(200, "van-7"), nil })
	server.Handle("greet", func(req *Request) (*Response, error) {
		_, name, err := server.RequestTimeout(req.From, "whoami", "get", nil, 3*time.Second)
		if err != nil {
			return nil, err
		}
		return Text(200, "hello "+string(name)), nil
	})
	// The server has to know the caller to call it back.
	clientCode, err := client.ContactCode()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := server.LearnContactCode(clientCode); err != nil {
		t.Fatal(err)
	}
	want(t, client, code, "greet", 200, "hello van-7")
}

func TestSlowHandlerRunsOnce(t *testing.T) {
	server, client, code := pair(t, WithWorkers(4))
	var runs atomic.Int32
	server.Handle("slow", func(*Request) (*Response, error) {
		runs.Add(1)
		time.Sleep(600 * time.Millisecond)
		return Text(200, "done"), nil
	})
	want(t, client, code, "slow", 200, "done")
	if n := runs.Load(); n != 1 {
		t.Fatalf("ran %d times", n)
	}
}

func TestFailingHandlerGetsThreeAttemptsThen500(t *testing.T) {
	server, client, code := pair(t)
	var errored, panicked atomic.Int32
	server.Handle("error", func(*Request) (*Response, error) {
		errored.Add(1)
		return nil, errors.New("password=hunter2")
	})
	server.On("panic", func(*Request, Reply) {
		panicked.Add(1)
		panic("password=hunter2")
	})
	start := time.Now()
	want(t, client, code, "error", 500, "the handler failed")
	if waited := time.Since(start); waited < retryDelay {
		t.Fatalf("third attempt came after %s", waited)
	}
	want(t, client, code, "panic", 500, "the handler failed")
	if e, p := errored.Load(), panicked.Load(); e != 3 || p != 3 {
		t.Fatalf("attempts: error=%d panic=%d, want 3", e, p)
	}
}

func TestReplyThatCannotBeSentIs500WithoutARerun(t *testing.T) {
	server, client, code := pair(t)
	var runs atomic.Int32
	server.Handle("unencodable", func(*Request) (*Response, error) {
		runs.Add(1)
		return JSON(200, make(chan int)), nil
	})
	server.Handle("huge", func(*Request) (*Response, error) {
		runs.Add(1)
		return &Response{Body: make([]byte, 17<<20)}, nil
	})
	want(t, client, code, "unencodable", 500, "the handler failed")
	want(t, client, code, "huge", 500, "the handler failed")
	if n := runs.Load(); n != 2 {
		t.Fatalf("ran %d times, want once each", n)
	}
}

func TestHandlerThatExitsItsGoroutineFailsLikeAnyOther(t *testing.T) {
	server, client, code := pair(t) // one worker: losing it would strand every later request
	var runs atomic.Int32
	server.Handle("goexit", func(*Request) (*Response, error) {
		runs.Add(1)
		runtime.Goexit()
		return nil, nil
	})
	server.On("replied", func(_ *Request, reply Reply) {
		reply(201, nil)
		runtime.Goexit()
	})
	server.Handle("ok", func(*Request) (*Response, error) { return Text(200, "ok"), nil })
	want(t, client, code, "goexit", 500, "the handler failed")
	want(t, client, code, "replied", 201, "")
	want(t, client, code, "ok", 200, "ok")
	if n := runs.Load(); n != 3 {
		t.Fatalf("ran %d times, want 3", n)
	}
}

func TestReplyLibhopRefusesIsFinal(t *testing.T) {
	server, client, code := pair(t)
	var runs atomic.Int32
	accepted := make(chan [2]bool, 3)
	server.On("huge", func(_ *Request, reply Reply) {
		runs.Add(1)
		first := reply(200, make([]byte, 17<<20))
		accepted <- [2]bool{first, reply(201, []byte("smaller"))}
		panic("after the refusal")
	})
	want(t, client, code, "huge", 500, "the handler failed")
	if got := <-accepted; got != [2]bool{} {
		t.Fatalf("replies reported sent: %v", got)
	}
	time.Sleep(100 * time.Millisecond) // a rerun would start on the next tick
	if n := runs.Load(); n != 1 {
		t.Fatalf("ran %d times, want once", n)
	}
}

func TestFirstReplyWins(t *testing.T) {
	server, client, code := pair(t)
	second := make(chan bool, 1)
	server.On("twice", func(_ *Request, reply Reply) {
		reply(201, []byte("first"))
		second <- reply(202, []byte("second"))
		panic("after replying") // answered already, so no rerun and no 500
	})
	want(t, client, code, "twice", 201, "first")
	if <-second {
		t.Fatal("second reply was sent")
	}
}

func TestUnknownServiceIs404UnlessItsHandlerArrivesInTime(t *testing.T) {
	server, client, code := pair(t)
	server.Handle("other", func(*Request) (*Response, error) { return nil, nil })
	late := time.AfterFunc(500*time.Millisecond, func() {
		server.Handle("late", func(*Request) (*Response, error) { return Text(200, "here"), nil })
	})
	defer late.Stop()
	want(t, client, code, "late", 200, "here")
	// Far more than libhop holds per sender: each one has to leave the queue.
	for i := 0; i < 70; i++ {
		go func() { _, _, _ = client.RequestTimeout(code, "nope", "call", nil, 5*time.Second) }()
	}
	want(t, client, code, "nope", 404, "no such service")
	want(t, client, code, "late", 200, "here")
}

func TestTimeoutKeepsTheRequestAndDropsItsLateReply(t *testing.T) {
	server, client, code := pair(t)
	release := make(chan struct{})
	ran := make(chan bool, 1)
	server.On("slow", func(_ *Request, reply Reply) {
		<-release
		ran <- reply(200, []byte("late"))
	})
	_, _, err := client.RequestTimeout(code, "slow", "call", nil, 200*time.Millisecond)
	var timeout *TimeoutError
	if !errors.As(err, &timeout) || len(timeout.RequestID) != 32 {
		t.Fatalf("got %v, want a TimeoutError with a request id", err)
	}
	close(release)
	if !<-ran {
		t.Fatal("reply was not sent")
	}
	eventually(t, "the late reply to be accepted", func() bool {
		client.mu.Lock()
		defer client.mu.Unlock()
		return len(client.timedOut) == 0
	})

	// A reply nobody here asked for stays queued for whoever did.
	dst, err := client.LearnContactCode(code)
	if err != nil {
		t.Fatal(err)
	}
	client.withNode(func(n *node) { _, err = n.sendServiceRequest(dst, "slow", "call", nil) })
	if err != nil {
		t.Fatal(err)
	}
	queued := func() (count int) {
		client.withNode(func(n *node) { count = len(n.takeServiceResponses()) })
		return count
	}
	eventually(t, "the unclaimed reply", func() bool { return queued() == 1 })
	time.Sleep(100 * time.Millisecond)
	if n := queued(); n != 1 {
		t.Fatalf("%d replies queued, want the unclaimed one", n)
	}
}

func TestTimedOutIdsAreForgottenOnceNoReplyCanCome(t *testing.T) {
	_, client, code := pair(t)
	start := time.Now()
	_, _, err := client.RequestTimeout(code, "silent", "call", nil, 50*time.Millisecond)
	var timeout *TimeoutError
	if !errors.As(err, &timeout) {
		t.Fatalf("got %v, want a TimeoutError", err)
	}
	key := string(timeout.RequestID)
	client.mu.Lock()
	forgetAt, kept := client.timedOut[key]
	// Age the id instead of waiting a day.
	client.timedOut[key], client.sweepAt = time.Now(), time.Time{}
	client.mu.Unlock()
	// 24 h held for the peer's key, then 24 h on the wire.
	if !kept || forgetAt.Before(start.Add(48*time.Hour)) || forgetAt.After(start.Add(49*time.Hour)) {
		t.Fatalf("kept=%v until %s, want 48 h", kept, forgetAt)
	}
	eventually(t, "the id to be forgotten", func() bool {
		client.mu.Lock()
		defer client.mu.Unlock()
		return len(client.timedOut) == 0
	})
}

func TestCloseWhileAHandlerRuns(t *testing.T) {
	server, client, code := pair(t)
	running, release, replied := make(chan struct{}), make(chan struct{}), make(chan bool)
	server.On("held", func(_ *Request, reply Reply) {
		close(running)
		<-release
		replied <- reply(200, nil)
	})
	go func() { _, _, _ = client.RequestTimeout(code, "held", "call", nil, time.Second) }()
	<-running
	server.Close()
	close(release)
	if <-replied {
		t.Fatal("replied on a closed endpoint")
	}
	if _, _, err := server.Request(code, "held", "call", nil); err == nil {
		t.Fatal("request on a closed endpoint did not fail")
	}
}

func eventually(t *testing.T, what string, ok func() bool) {
	t.Helper()
	for deadline := time.Now().Add(5 * time.Second); !ok(); time.Sleep(10 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatal("timed out waiting for " + what)
		}
	}
}
