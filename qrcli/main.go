package main

import (
	"bufio"
	"flag"
	"fmt"
	"os"

	"github.com/skip2/go-qrcode"
)

func main() {
	flag.Parse()
	data := ""
	if flag.NArg() > 0 {
		data = flag.Arg(0)
	} else {
		scanner := bufio.NewScanner(os.Stdin)
		for scanner.Scan() {
			data += scanner.Text() + "\n"
		}
	}
	if data == "" {
		fmt.Fprintln(os.Stderr, "Usage: qrcli [data] or pipe data to stdin")
		os.Exit(1)
	}
	qr, err := qrcode.New(data, qrcode.Low)
	if err != nil {
		fmt.Fprintf(os.Stderr, "Error: %v\n", err)
		os.Exit(1)
	}
	fmt.Println(qr.ToSmallString(false))
}