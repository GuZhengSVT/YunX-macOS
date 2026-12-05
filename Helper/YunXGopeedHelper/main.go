// YunX-macOS Gopeed Helper (GPL-3.0, based on github.com/GopeedLab/gopeed v2.0.0)
package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"

	"github.com/GopeedLab/gopeed/pkg/base"
	"github.com/GopeedLab/gopeed/pkg/rest"
	"github.com/GopeedLab/gopeed/pkg/rest/model"
)

func ensureTrailingSlash(p string) string {
	if strings.HasSuffix(p, string(filepath.Separator)) {
		return p
	}
	return p + string(filepath.Separator)
}

func main() {
	storageDir := flag.String("storage-dir", "", "BoltDB storage directory")
	tempDir := flag.String("temp-dir", "", "Temporary download directory")
	downloadDir := flag.String("download-dir", "", "Default download directory")
	maxRunning := flag.Int("max-running", 3, "Initial max running tasks")
	flag.Parse()

	token := strings.TrimSpace(os.Getenv("YUNX_GOPEED_TOKEN"))
	if token == "" {
		fmt.Fprintln(os.Stderr, "YUNX_GOPEED_TOKEN is required")
		os.Exit(2)
	}
	if *storageDir == "" || *tempDir == "" || *downloadDir == "" {
		fmt.Fprintln(os.Stderr, "--storage-dir, --temp-dir, and --download-dir are required")
		os.Exit(2)
	}
	_ = os.MkdirAll(*storageDir, 0o755)
	_ = os.MkdirAll(*tempDir, 0o755)
	_ = os.MkdirAll(*downloadDir, 0o755)
	if err := os.Chdir(*storageDir); err != nil {
		fmt.Fprintf(os.Stderr, "chdir storage-dir failed: %v\n", err)
		os.Exit(1)
	}

	mr := *maxRunning
	if mr < 1 {
		mr = 1
	}
	apiEnable := true
	cfg := &model.StartConfig{
		Network:         "tcp",
		Address:         "127.0.0.1:0",
		ApiEnable:       &apiEnable,
		MCPEnable:       false,
		WebEnable:       false,
		ProductionMode:  true,
		NativeMode:      false,
		RefreshInterval: 500,
		Storage:         model.StorageBolt,
		StorageDir:      ensureTrailingSlash(*storageDir),
		TempDir:         ensureTrailingSlash(*tempDir),
		ApiToken:        token,
		DownloadConfig: &base.DownloaderStoreConfig{
			DownloadDir:    *downloadDir,
			MaxRunning:     mr,
			AutoStartTasks: false,
			ProtocolConfig: map[string]any{},
		},
	}

	port, err := rest.Start(cfg)
	if err != nil {
		fmt.Fprintf(os.Stderr, "rest.Start failed: %v\n", err)
		os.Exit(1)
	}

	out, _ := json.Marshal(struct {
		Port int `json:"port"`
	}{Port: port})
	fmt.Println(string(out))
	_ = os.Stdout.Sync()

	done := make(chan struct{}, 1)
	go func() {
		_, _ = io.Copy(io.Discard, os.Stdin)
		select {
		case done <- struct{}{}:
		default:
		}
	}()

	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)

	select {
	case <-done:
	case <-sigCh:
	}

	rest.Stop()
}
