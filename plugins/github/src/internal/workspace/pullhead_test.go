package workspace

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// prFixture is a repository whose origin carries a pull request branch and
// its refs/pull/<n>/head, plus a second clone that stands in for the pull
// request's author pushing from elsewhere.
type prFixture struct {
	t        *testing.T
	root     string
	repo     string
	gitDir   string
	author   string
	branch   string
	pullRef  string
	initHead string
}

func newPRFixture(t *testing.T) *prFixture {
	t.Helper()
	root, repo := setupTestRepo(t)
	// Removal matches the path git registered, which resolves a symlinked
	// temporary directory.
	root, err := filepath.EvalSymlinks(root)
	if err != nil {
		t.Fatal(err)
	}
	gitDir := filepath.Join(root, filepath.FromSlash(repo), "main")
	origin := gitOutput(t, gitDir, "remote", "get-url", "origin")

	author := filepath.Join(t.TempDir(), "author")
	runGitT(t, t.TempDir(), "clone", origin, author)
	runGitT(t, author, "config", "user.email", "author@test.com")
	runGitT(t, author, "config", "user.name", "Author")

	f := &prFixture{t: t, root: root, repo: repo, gitDir: gitDir, author: author, branch: "feat/x", pullRef: "pull/1/head"}
	runGitT(t, author, "checkout", "-b", f.branch)
	f.initHead = f.authorCommit("first PR commit")
	f.publish()
	return f
}

// authorCommit records a commit on the author's PR branch and returns it.
func (f *prFixture) authorCommit(msg string) string {
	f.t.Helper()
	runGitT(f.t, f.author, "commit", "--allow-empty", "-m", msg)
	return gitOutput(f.t, f.author, "rev-parse", "HEAD")
}

// publish force-pushes the author's PR branch and its pull ref, the way
// GitHub moves refs/pull/<n>/head along with the head branch.
func (f *prFixture) publish() {
	f.t.Helper()
	runGitT(f.t, f.author, "push", "--force", "origin", "HEAD:refs/heads/"+f.branch, "HEAD:refs/"+f.pullRef)
}

// rewrite replaces the author's PR branch with a new commit on main, as a
// rebase or force-push does, and publishes it.
func (f *prFixture) rewrite(msg string) string {
	f.t.Helper()
	runGitT(f.t, f.author, "reset", "--hard", "origin/main")
	sha := f.authorCommit(msg)
	f.publish()
	return sha
}

// deleteHeadBranch removes the PR's remote branch, as merging with
// automatic head-branch deletion does, leaving only the pull ref.
func (f *prFixture) deleteHeadBranch() {
	f.t.Helper()
	runGitT(f.t, f.author, "push", "origin", "--delete", f.branch)
}

func (f *prFixture) params(branch, sha string, reset bool) AddParams {
	return AddParams{
		Repo:                f.repo,
		Branch:              branch,
		BaseBranch:          f.branch,
		SessionName:         "pr-1",
		PullHead:            &PullHead{Ref: f.pullRef, SHA: sha},
		ResetDivergedBranch: reset,
	}
}

// session adds a worktree, optionally commits unpushed work in it, and
// destroys it while keeping the branch, the way a default destroy does.
func (f *prFixture) session(mgr *Manager, branch, sha string, unpushed bool) string {
	f.t.Helper()
	info, err := mgr.Add(context.Background(), f.params(branch, sha, false))
	if err != nil {
		f.t.Fatalf("first Add: %v", err)
	}
	head := gitOutput(f.t, info.WorktreePath, "rev-parse", "HEAD")
	if unpushed {
		runGitT(f.t, info.WorktreePath, "commit", "--allow-empty", "-m", "unpushed work")
		head = gitOutput(f.t, info.WorktreePath, "rev-parse", "HEAD")
	}
	if err := mgr.RemoveByPath(context.Background(), info.WorktreePath, f.gitDir, branch, true, false); err != nil {
		f.t.Fatalf("RemoveByPath: %v", err)
	}
	return head
}

func gitOutput(t *testing.T, dir string, args ...string) string {
	t.Helper()
	cmd := exec.Command("git", args...)
	cmd.Dir = dir
	out, err := cmd.Output()
	if err != nil {
		t.Fatalf("git %v: %v", args, err)
	}
	return strings.TrimSpace(string(out))
}

var prBranches = []struct {
	name   string
	branch string
}{
	{"untagged", "feat/x"},
	{"tagged", "feat/x+review"},
}

func TestAdd_PRRecreatedAfterPushStartsAtPRHead(t *testing.T) {
	for _, tc := range prBranches {
		t.Run(tc.name, func(t *testing.T) {
			f := newPRFixture(t)
			mgr := NewManager(f.root)
			f.session(mgr, tc.branch, f.initHead, false)

			head := f.authorCommit("second PR commit")
			f.publish()

			info, err := mgr.Add(context.Background(), f.params(tc.branch, head, false))
			if err != nil {
				t.Fatalf("Add: %v", err)
			}
			if got := gitOutput(t, info.WorktreePath, "rev-parse", "HEAD"); got != head {
				t.Errorf("worktree HEAD = %s, want the PR head %s", got, head)
			}
			if len(info.Warnings) != 0 {
				t.Errorf("a fast-forward must not warn, got %q", info.Warnings)
			}
		})
	}
}

func TestAdd_PRRecreatedKeepsUnpushedCommits(t *testing.T) {
	for _, tc := range prBranches {
		t.Run(tc.name, func(t *testing.T) {
			f := newPRFixture(t)
			mgr := NewManager(f.root)
			local := f.session(mgr, tc.branch, f.initHead, true)

			info, err := mgr.Add(context.Background(), f.params(tc.branch, f.initHead, false))
			if err != nil {
				t.Fatalf("Add: %v", err)
			}
			if got := gitOutput(t, info.WorktreePath, "rev-parse", "HEAD"); got != local {
				t.Errorf("worktree HEAD = %s, want the local branch %s with its unpushed commit", got, local)
			}
			if len(info.Warnings) != 0 {
				t.Errorf("a branch ahead of the PR head must not warn, got %q", info.Warnings)
			}
		})
	}
}

func TestAdd_PRDivergedBranchIsKeptWithWarningNamingBothCommits(t *testing.T) {
	for _, tc := range prBranches {
		t.Run(tc.name, func(t *testing.T) {
			f := newPRFixture(t)
			mgr := NewManager(f.root)
			local := f.session(mgr, tc.branch, f.initHead, true)
			head := f.rewrite("rewritten PR commit")

			info, err := mgr.Add(context.Background(), f.params(tc.branch, head, false))
			if err != nil {
				t.Fatalf("Add: %v", err)
			}
			if got := gitOutput(t, info.WorktreePath, "rev-parse", "HEAD"); got != local {
				t.Errorf("worktree HEAD = %s, want the diverged local branch %s kept", got, local)
			}
			assertDivergenceWarning(t, info.Warnings, local, head)
		})
	}
}

func TestAdd_PRDivergedBranchResetsToPRHeadWhenOptedIn(t *testing.T) {
	for _, tc := range prBranches {
		t.Run(tc.name, func(t *testing.T) {
			f := newPRFixture(t)
			mgr := NewManager(f.root)
			f.session(mgr, tc.branch, f.initHead, true)
			head := f.rewrite("rewritten PR commit")

			info, err := mgr.Add(context.Background(), f.params(tc.branch, head, true))
			if err != nil {
				t.Fatalf("Add: %v", err)
			}
			if got := gitOutput(t, info.WorktreePath, "rev-parse", "HEAD"); got != head {
				t.Errorf("worktree HEAD = %s, want the PR head %s", got, head)
			}
		})
	}
}

func TestAdd_PRWithDeletedHeadBranchFollowsPullRef(t *testing.T) {
	for _, tc := range prBranches {
		t.Run(tc.name, func(t *testing.T) {
			f := newPRFixture(t)
			mgr := NewManager(f.root)
			f.session(mgr, tc.branch, f.initHead, false)

			head := f.authorCommit("last PR commit")
			f.publish()
			f.deleteHeadBranch()

			info, err := mgr.Add(context.Background(), f.params(tc.branch, head, false))
			if err != nil {
				t.Fatalf("Add: %v", err)
			}
			if got := gitOutput(t, info.WorktreePath, "rev-parse", "HEAD"); got != head {
				t.Errorf("worktree HEAD = %s, want the pull ref head %s", got, head)
			}
		})
	}
}

func TestAdd_PRWithDeletedHeadBranchWarnsOnDivergence(t *testing.T) {
	f := newPRFixture(t)
	mgr := NewManager(f.root)
	local := f.session(mgr, f.branch, f.initHead, true)
	head := f.rewrite("rewritten PR commit")
	f.deleteHeadBranch()

	info, err := mgr.Add(context.Background(), f.params(f.branch, head, false))
	if err != nil {
		t.Fatalf("Add must not fail on a diverged branch, got: %v", err)
	}
	if got := gitOutput(t, info.WorktreePath, "rev-parse", "HEAD"); got != local {
		t.Errorf("worktree HEAD = %s, want the diverged local branch %s kept", got, local)
	}
	assertDivergenceWarning(t, info.Warnings, local, head)
}

func TestAdd_PRFirstSessionStartsAtPRHeadAndTracksHeadBranch(t *testing.T) {
	for _, tc := range prBranches {
		t.Run(tc.name, func(t *testing.T) {
			f := newPRFixture(t)
			mgr := NewManager(f.root)

			info, err := mgr.Add(context.Background(), f.params(tc.branch, f.initHead, false))
			if err != nil {
				t.Fatalf("Add: %v", err)
			}
			if got := gitOutput(t, info.WorktreePath, "rev-parse", "HEAD"); got != f.initHead {
				t.Errorf("worktree HEAD = %s, want the PR head %s", got, f.initHead)
			}
			if got := gitOutput(t, info.WorktreePath, "rev-parse", "--abbrev-ref", "@{upstream}"); got != "origin/"+f.branch {
				t.Errorf("upstream = %q, want origin/%s", got, f.branch)
			}
		})
	}
}

func TestAdd_PRHeadMissingAfterFetchIsAnError(t *testing.T) {
	f := newPRFixture(t)
	mgr := NewManager(f.root)

	_, err := mgr.Add(context.Background(), f.params(f.branch, strings.Repeat("0", 40), false))
	if err == nil {
		t.Fatal("expected Add to fail when the PR head commit is not in the fetched objects")
	}
	if _, statErr := os.Stat(mgr.WorktreePath(f.repo, f.branch)); statErr == nil {
		t.Error("a failed Add must not leave a worktree behind")
	}
}

func assertDivergenceWarning(t *testing.T, warnings []string, local, head string) {
	t.Helper()
	if len(warnings) != 1 {
		t.Fatalf("warnings = %q, want exactly one divergence warning", warnings)
	}
	for _, sha := range []string{local, head} {
		if !strings.Contains(warnings[0], sha[:12]) {
			t.Errorf("warning %q does not name commit %s", warnings[0], sha)
		}
	}
}
