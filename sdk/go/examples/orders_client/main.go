// Reserves parts from examples/orders_server, using the contact code it prints.
//
//	go run ./examples/orders_client <contact code> [host] [port]
package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"os"
	"strconv"

	hop "github.com/hopmesh/hop-sdk-go"
)

type order struct {
	ID   string `json:"id"`
	Part string `json:"part"`
	Qty  int    `json:"qty"`
}

type answer struct {
	Part  string `json:"part"`
	Qty   int    `json:"qty"`
	Left  int    `json:"left"`
	Error string `json:"error"`
}

func main() {
	if len(os.Args) < 2 {
		log.Fatal("usage: orders_client <contact code> [host] [port]")
	}
	code, host, port := os.Args[1], "localhost", 9944
	if len(os.Args) > 2 {
		host = os.Args[2]
	}
	if len(os.Args) > 3 {
		var err error
		if port, err = strconv.Atoi(os.Args[3]); err != nil {
			log.Fatalf("port: %v", err)
		}
	}

	client, err := hop.New()
	if err != nil {
		log.Fatal(err)
	}
	defer client.Close()
	if _, err := hop.Dial(client, host, port); err != nil {
		log.Fatal(err)
	}

	for _, o := range []order{{"van-7-1", "belt-a42", 2}, {"van-7-2", "belt-a42", 4}} {
		args, err := json.Marshal(o)
		if err != nil {
			log.Fatal(err)
		}
		status, body, err := client.Request(code, "parts/orders", "reserve", args)
		var timeout *hop.TimeoutError
		if errors.As(err, &timeout) {
			// Not cancelled: the order can still be placed, and its id keeps a retry from doubling it.
			log.Fatalf("no reply yet to request %x: %v", timeout.RequestID, err)
		} else if err != nil {
			log.Fatal(err)
		}
		var a answer
		if err := json.Unmarshal(body, &a); err != nil {
			log.Fatalf("%d %s", status, body)
		}
		if a.Error != "" {
			fmt.Println(status, a.Error)
		} else {
			fmt.Printf("%d reserved %d x %s, %d left\n", status, a.Qty, a.Part, a.Left)
		}
	}
}
