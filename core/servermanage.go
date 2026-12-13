package chriscord

// servermanage.go — Server Settings in the app (for members whose roles
// have Manage Server or Manage Channels; chriscord-server manage.rs), and
// the server version check in the server sheet. The same as the desktop's
// servermanage.go: keep them in step.

import (
	"bytes"
	"context"
	"embed"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"
)

// ManageRequest sends one request to the connected server's /api/manage/
// endpoints and returns the JSON it answers with. body is JSON text (""
// for none). Only /api/manage/ paths.
func (c *Client) ManageRequest(method, path, body string) (string, error) {
	if !strings.HasPrefix(path, "/api/manage/") || strings.Contains(path, "..") || strings.ContainsAny(path, "?#") {
		return "", errors.New("not a server settings request")
	}
	switch method {
	case "GET", "POST", "PUT", "PATCH", "DELETE":
	default:
		return "", errors.New("unsupported method")
	}
	var rd io.Reader
	if body != "" {
		if !json.Valid([]byte(body)) {
			return "", errors.New("invalid request body")
		}
		rd = strings.NewReader(body)
	}
	return c.manageDo(method, path, "application/json", rd)
}

// ManageUploadImage sets the server's icon or banner ("icon" / "banner")
// to an image the app has already cropped (or an animated one as it is).
func (c *Client) ManageUploadImage(kind string, data []byte) error {
	if kind != "icon" && kind != "banner" {
		return errors.New("unknown image")
	}
	if len(data) == 0 {
		return errors.New("not an image")
	}
	if len(data) > 8<<20 {
		return errors.New("the picture has to be 8 MB or smaller")
	}
	_, err := c.manageDo("POST", "/api/manage/server/"+kind, http.DetectContentType(data), bytes.NewReader(data))
	return err
}

// ManageRemoveImage takes the server's icon or banner away.
func (c *Client) ManageRemoveImage(kind string) error {
	if kind != "icon" && kind != "banner" {
		return errors.New("unknown image")
	}
	_, err := c.manageDo("DELETE", "/api/manage/server/"+kind, "", nil)
	return err
}

func (c *Client) manageDo(method, path, contentType string, body io.Reader) (string, error) {
	c.mu.Lock()
	domain, token := c.domain, c.token
	c.mu.Unlock()
	if domain == "" {
		return "", errors.New("not connected")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, method, normaliseHTTP(domain)+path, body)
	if err != nil {
		return "", err
	}
	if body != nil && contentType != "" {
		req.Header.Set("Content-Type", contentType)
	}
	req.Header.Set("X-Session-Token", token)
	// Uploads can take longer than httpClient's timeout on a slow
	// connection; the context above bounds it instead.
	client := &http.Client{Transport: httpClient.Transport}
	resp, err := client.Do(req)
	if err != nil {
		return "", fmt.Errorf("network error: %w", err)
	}
	defer resp.Body.Close()
	data, _ := io.ReadAll(io.LimitReader(resp.Body, 4<<20))
	if resp.StatusCode == http.StatusNotFound && !bytes.Contains(data, []byte(`"error"`)) {
		return "", errors.New("this server needs updating to change its settings from the app")
	}
	if resp.StatusCode >= 400 {
		var e struct {
			Error string `json:"error"`
		}
		if json.Unmarshal(data, &e) == nil && e.Error != "" {
			return "", &httpError{resp.StatusCode, e.Error}
		}
		return "", &httpError{resp.StatusCode, fmt.Sprintf("HTTP %d", resp.StatusCode)}
	}
	return string(data), nil
}

// ── Server version check ────────────────────────────────────────────────────
//
// A server says which commit of chriscord-server it was built from
// (/api/info "build"). This app carries the official repository's history
// (core/servercommits/official.txt, written by build-core.sh through
// scripts/server-commits.sh), so it checks that commit itself, without
// asking anyone:
//
//   - the newest commit in the list: up to date
//   - an older one: official, N commits behind (out of date past a month)
//   - not in the list: not an official build (a fork, someone's own
//     changes, unpushed commits) — unless it's newer than everything the
//     list knows, when this app may simply be older than the server
//
// The list is part of the app, so a signed release covers it. It's what
// the server claims, though: one set on lying can name any official commit.

//go:embed servercommits
var serverCommitsFS embed.FS

const serverOutdatedAfter = 30 * 24 * time.Hour

// ServerBuildCheck is what the server sheet shows about a server's version.
type ServerBuildCheck struct {
	// "current", "behind", "outdated", "unofficial", or "newer" (not in this
	// app's list, but made after its newest commit).
	Status string `json:"status"`
	// How many official commits are newer than the server's.
	Behind int `json:"behind"`
	// Days between the server's commit and the newest official one.
	DaysBehind int `json:"days_behind"`
	// The newest official commit this app knows about, and when it was made.
	LatestCommit string `json:"latest_commit"`
	LatestDate   string `json:"latest_date"`
}

type officialHistory struct {
	order []string         // newest first
	index map[string]int   // commit → position in order
	times map[string]int64 // commit → commit time (Unix)
}

var (
	officialOnce sync.Once
	official     *officialHistory
)

func loadOfficialHistory() *officialHistory {
	officialOnce.Do(func() {
		data, err := serverCommitsFS.ReadFile("servercommits/official.txt")
		if err != nil {
			return // built without it
		}
		official = parseOfficialHistory(data)
	})
	return official
}

func parseOfficialHistory(data []byte) *officialHistory {
	h := &officialHistory{index: map[string]int{}, times: map[string]int64{}}
	for _, line := range strings.Split(string(data), "\n") {
		f := strings.Fields(line)
		if len(f) != 2 || strings.HasPrefix(line, "#") || len(f[0]) != 40 {
			continue
		}
		t, err := strconv.ParseInt(f[1], 10, 64)
		if err != nil {
			continue
		}
		c := strings.ToLower(f[0])
		if _, dup := h.index[c]; dup {
			continue
		}
		h.index[c] = len(h.order)
		h.order = append(h.order, c)
		h.times[c] = t
	}
	if len(h.order) == 0 {
		return nil
	}
	return h
}

// CheckServerBuild checks a server's commit (and the date it gives for it,
// RFC 3339) against the official history built into this app; JSON
// ServerBuildCheck.
func (c *Client) CheckServerBuild(commit, commitDate string) (string, error) {
	res, err := checkServerBuild(loadOfficialHistory(), commit, commitDate)
	if err != nil {
		return "", err
	}
	b, err := json.Marshal(res)
	return string(b), err
}

func checkServerBuild(h *officialHistory, commit, commitDate string) (*ServerBuildCheck, error) {
	commit = strings.ToLower(strings.TrimSpace(commit))
	if len(commit) != 40 || strings.Trim(commit, "0123456789abcdef") != "" {
		return nil, fmt.Errorf("the server didn't say which commit it runs")
	}
	if h == nil {
		return nil, fmt.Errorf("this copy of the app was built without the official server history, so it can't check")
	}
	newest := h.order[0]
	res := &ServerBuildCheck{LatestCommit: newest, LatestDate: time.Unix(h.times[newest], 0).UTC().Format(time.RFC3339)}
	i, ok := h.index[commit]
	if !ok {
		res.Status = "unofficial"
		// Made after anything this app knows: maybe just a newer server.
		if t, err := time.Parse(time.RFC3339, commitDate); err == nil && t.Unix() > h.times[newest] {
			res.Status = "newer"
		}
		return res, nil
	}
	if i == 0 {
		res.Status = "current"
		return res, nil
	}
	res.Status, res.Behind = "behind", i
	gap := time.Duration(h.times[newest]-h.times[commit]) * time.Second
	if gap > 0 {
		res.DaysBehind = int(gap.Hours() / 24)
		if gap >= serverOutdatedAfter {
			res.Status = "outdated"
		}
	}
	return res, nil
}
