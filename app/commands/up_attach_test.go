package commands

import (
	"path/filepath"
	"testing"

	"github.com/kecbigmt/plecture/app/internal/config"
	"github.com/kecbigmt/plecture/app/internal/service"
	"github.com/kecbigmt/plecture/app/internal/state"
)

func TestAutoAttach_ATerminalWithoutTheAttachVerbReturnsCleanly(t *testing.T) {
	configPath, _ := projectInvocationFixture(t)
	configHome := filepath.Dir(configPath)
	writeTestFile(t, filepath.Join(configHome, "workflows", "watch.toml"), "[watch]\nkind = \"workflow\"\nresource = \"issue\"\n[[watch.nodes]]\nuses = \"pane\"\n")
	writeTestFile(t, filepath.Join(configHome, "tasks", "pane.toml"), `[pane]
kind = "effect"
scope = "session"
[pane.setup]
type = "shell"
script = "echo '{}'"
[pane.health.alive]
type = "noop"
[pane.terminal.capture]
type = "shell"
script = "echo view"
`)
	cfg, err := config.Load()
	if err != nil {
		t.Fatal(err)
	}
	store := state.NewStore("")
	up, err := service.Up(cfg, store, service.UpParams{Identifier: "https://forge.example/issues/1", Workflow: "watch", Tag: "work"})
	if err != nil {
		t.Fatalf("up: %v", err)
	}

	if err := autoAttach(cfg, store, up.SessionName); err != nil {
		t.Fatalf("autoAttach = %v, want nil for a terminal that declares no attach verb", err)
	}
}
