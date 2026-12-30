// The parts desk: a technician reserves a part from their van's stock list. Run it, then give
// examples/orders_client the contact code it prints.
//
//	go run ./examples/orders_server
package main

import (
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

type receipt struct {
	Part string `json:"part"`
	Qty  int    `json:"qty"`
	Left int    `json:"left"`
}

func main() {
	port := 9944
	if p := os.Getenv("PORT"); p != "" {
		var err error
		if port, err = strconv.Atoi(p); err != nil {
			log.Fatalf("PORT: %v", err)
		}
	}
	server, err := hop.New()
	if err != nil {
		log.Fatal(err)
	}

	// Handlers run one at a time by default, so these maps need no lock.
	stock := map[string]int{"belt-a42": 5}
	placed := map[string]receipt{} // order id -> answer, so a repeat is not reserved twice

	server.Handle("parts/orders", func(req *hop.Request) (*hop.Response, error) {
		var o order
		if err := req.JSON(&o); err != nil || o.Qty < 1 {
			return hop.Text(400, "bad order"), nil
		}
		answer, repeat := placed[o.ID]
		if !repeat {
			left := stock[o.Part]
			if o.Qty > left {
				return hop.JSON(409, map[string]string{"error": fmt.Sprintf("only %d left", left)}), nil
			}
			stock[o.Part] = left - o.Qty
			answer = receipt{Part: o.Part, Qty: o.Qty, Left: stock[o.Part]}
			placed[o.ID] = answer
		}
		return hop.JSON(201, answer), nil
	})

	if _, err := hop.Listen(server, port); err != nil {
		log.Fatal(err)
	}
	code, err := server.ContactCode()
	if err != nil {
		log.Fatal(err)
	}
	fmt.Println("contact code:", code)
	select {} // keep serving
}
