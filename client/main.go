// 営業日MCPサーバーをAIから呼ばせる。
//
//	go run .          ... MCPあり/なしの両方を流して比較する
//
// MCPなしの回は、AIが自前の知識だけで答える。
// 会社の休業日は知らないので、ここで差が出るはず。
package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"strings"
)

// 聞く内容。年末年始をまたぐので、会社の休業日を知らないと答えられない。
const question = `2026年12月28日から3営業日後は何月何日ですか。日付だけ簡潔に答えてください。`

const runs = 3

func apiKey() string {
	return strings.TrimSpace(os.Getenv("ANTHROPIC_API_KEY"))
}

func mcpURL() string {
	return strings.TrimSpace(os.Getenv("MCP_URL"))
}

type result struct {
	text      string
	toolCalls []string
}

func ask(useMCP bool) (result, error) {
	body := map[string]any{
		"model":      "claude-sonnet-4-6",
		"max_tokens": 1000,
		"messages": []map[string]string{
			{"role": "user", "content": question},
		},
	}
	if useMCP {
		body["mcp_servers"] = []map[string]any{
			{"type": "url", "url": mcpURL(), "name": "business-days"},
		}
	}

	raw, err := json.Marshal(body)
	if err != nil {
		return result{}, err
	}

	req, err := http.NewRequest("POST",
		"https://api.anthropic.com/v1/messages", bytes.NewReader(raw))
	if err != nil {
		return result{}, err
	}
	req.Header.Set("content-type", "application/json")
	req.Header.Set("x-api-key", apiKey())
	req.Header.Set("anthropic-version", "2023-06-01")
	if useMCP {
		req.Header.Set("anthropic-beta", "mcp-client-2025-04-04")
	}

	res, err := http.DefaultClient.Do(req)
	if err != nil {
		return result{}, err
	}
	defer res.Body.Close()

	resBody, err := io.ReadAll(res.Body)
	if err != nil {
		return result{}, err
	}
	if res.StatusCode != http.StatusOK {
		return result{}, fmt.Errorf("status %d: %s", res.StatusCode, resBody)
	}

	var parsed struct {
		Content []struct {
			Type string `json:"type"`
			Text string `json:"text"`
			Name string `json:"name"`
		} `json:"content"`
	}
	if err := json.Unmarshal(resBody, &parsed); err != nil {
		return result{}, err
	}

	var out result
	var sb strings.Builder
	for _, item := range parsed.Content {
		switch item.Type {
		case "text":
			sb.WriteString(item.Text)
		case "mcp_tool_use":
			out.toolCalls = append(out.toolCalls, item.Name)
		}
	}
	out.text = strings.TrimSpace(sb.String())
	return out, nil
}

func run(label string, useMCP bool) {
	dir := "out"
	if err := os.MkdirAll(dir, 0o755); err != nil {
		panic(err)
	}

	fmt.Printf("\n===== %s =====\n", label)
	var sb strings.Builder
	sb.WriteString("質問: " + question + "\n\n")

	for i := 1; i <= runs; i++ {
		r, err := ask(useMCP)
		if err != nil {
			fmt.Fprintf(os.Stderr, "%s run %d: %v\n", label, i, err)
			continue
		}
		calls := "(なし)"
		if len(r.toolCalls) > 0 {
			calls = strings.Join(r.toolCalls, ", ")
		}
		fmt.Printf("run %d [ツール: %s]\n%s\n\n", i, calls, r.text)
		fmt.Fprintf(&sb, "--- run %d [ツール: %s] ---\n%s\n\n", i, calls, r.text)
	}

	path := fmt.Sprintf("%s/%s.txt", dir, label)
	if err := os.WriteFile(path, []byte(sb.String()), 0o644); err != nil {
		panic(err)
	}
}

func main() {
	if apiKey() == "" {
		fmt.Fprintln(os.Stderr, "ANTHROPIC_API_KEY を設定してください")
		os.Exit(1)
	}
	if mcpURL() == "" {
		fmt.Fprintln(os.Stderr, "MCP_URL を設定してください")
		os.Exit(1)
	}

	run("without-mcp", false)
	run("with-mcp", true)
}
