// Calls a self-hosted Hop endpoint over TCP using the address and contact code printed by the server.
//
//	go run ./examples/client <server-address> <contact-code> [host] [port]
package main

import (
	"fmt"
	"os"
	"strconv"

	hop "github.com/hopmesh/hop-sdk-go"
)

func main() {
	if len(os.Args) < 3 {
		fmt.Fprintln(os.Stderr, "usage: go run ./examples/client <server-address> <contact-code> [host] [port]")
		os.Exit(2)
	}
	address := os.Args[1]
	host := "localhost"
	if len(os.Args) > 3 {
		host = os.Args[3]
	}
	port := 9944
	if len(os.Args) > 4 {
		port, _ = strconv.Atoi(os.Args[4])
	}

	client, err := hop.New()
	if err != nil {
		fmt.Println("open:", err)
		os.Exit(1)
	}
	defer client.Close()
	if _, err := client.LearnContactCode(os.Args[2]); err != nil {
		fmt.Fprintln(os.Stderr, "contact code:", err)
		os.Exit(1)
	}
	if _, err := hop.Dial(client, host, port); err != nil {
		fmt.Println("dial:", err)
		os.Exit(1)
	}

	status, body, err := client.Request(address, "acme/orders", "create", []byte(`{"item":"widget","qty":3}`))
	if err != nil {
		fmt.Fprintln(os.Stderr, "request failed:", err)
		os.Exit(1)
	}
	fmt.Printf("<- %d %s\n", status, body)
}
