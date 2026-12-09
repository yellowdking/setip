package main

import (
	"context"
	"os"

	"github.com/yellowdking/setip/internal/cli"
)

func main() {
	app := cli.NewApp()
	os.Exit(app.Run(context.Background(), os.Args[1:]))
}
