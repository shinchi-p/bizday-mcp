// 営業日計算を提供するMCPサーバー。
// 公式SDKを使わず、JSON-RPC 2.0 を直接扱う。
// 対応するメソッドは initialize / tools/list / tools/call の3つだけ。
package main

import (
	"encoding/json"
	"fmt"
	"log"
	"net/http"
	"os"
	"time"
)

const protocolVersion = "2025-06-18"

// 会社の休業日。
// 国民の祝日と、会社独自の休業日をまとめて持つ。
// AIが推測で埋められない情報は、こうして明示的に持つしかない。
var closedDays = map[string]string{
	"2026-12-29": "年末年始休業",
	"2026-12-30": "年末年始休業",
	"2026-12-31": "年末年始休業",
	"2027-01-01": "元日",
	"2027-01-02": "年末年始休業",
	"2027-01-03": "年末年始休業",
	"2027-01-04": "年末年始休業",
	"2027-01-11": "成人の日",
	"2027-02-11": "建国記念の日",
	"2027-02-23": "天皇誕生日",
}

type jsonrpcRequest struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id"`
	Method  string          `json:"method"`
	Params  json.RawMessage `json:"params"`
}

type jsonrpcResponse struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id"`
	Result  any             `json:"result,omitempty"`
	Error   *jsonrpcError   `json:"error,omitempty"`
}

type jsonrpcError struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

// isClosed は休業日かどうかと、その理由を返す。
func isClosed(d time.Time) (bool, string) {
	switch d.Weekday() {
	case time.Saturday:
		return true, "土曜日"
	case time.Sunday:
		return true, "日曜日"
	}
	if reason, ok := closedDays[d.Format("2006-01-02")]; ok {
		return true, reason
	}
	return false, ""
}

// addBusinessDays は from から days 営業日後の日付を返す。
// 経過した休業日も記録して返す。
func addBusinessDays(from time.Time, days int) (time.Time, []string) {
	var skipped []string
	d := from
	for remaining := days; remaining > 0; {
		d = d.AddDate(0, 0, 1)
		if closed, reason := isClosed(d); closed {
			skipped = append(skipped,
				fmt.Sprintf("%s (%s)", d.Format("2006-01-02"), reason))
			continue
		}
		remaining--
	}
	return d, skipped
}

func main() {
	port := os.Getenv("PORT")
	if port == "" {
		port = "8080"
	}
	http.HandleFunc("/mcp", handleMCP)
	log.Printf("起動しました http://localhost:%s/mcp", port)
	if err := http.ListenAndServe(":"+port, nil); err != nil {
		log.Fatal(err)
	}
}

func handleMCP(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}

	var req jsonrpcRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeError(w, nil, -32700, "JSONを解析できません")
		return
	}
	log.Printf("method=%s", req.Method)

	switch req.Method {
	case "initialize":
		writeResult(w, req.ID, map[string]any{
			"protocolVersion": protocolVersion,
			"capabilities":    map[string]any{"tools": map[string]any{}},
			"serverInfo": map[string]any{
				"name":    "business-days",
				"version": "0.1.0",
			},
		})

	case "notifications/initialized":
		w.WriteHeader(http.StatusAccepted)

	case "tools/list":
		writeResult(w, req.ID, map[string]any{
			"tools": []map[string]any{
				{
					"name": "add_business_days",
					"description": "指定した日付から N 営業日後の日付を返します。" +
						"土日・祝日・当社の休業日を除いて計算します。" +
						"納期や締切を計算するときは必ずこのツールを使ってください。",
					"inputSchema": map[string]any{
						"type": "object",
						"properties": map[string]any{
							"from": map[string]any{
								"type":        "string",
								"description": "起算日 (YYYY-MM-DD)",
							},
							"days": map[string]any{
								"type":        "integer",
								"description": "加算する営業日数",
							},
						},
						"required": []string{"from", "days"},
					},
				},
			},
		})

	case "tools/call":
		var p struct {
			Name      string `json:"name"`
			Arguments struct {
				From string `json:"from"`
				Days int    `json:"days"`
			} `json:"arguments"`
		}
		if err := json.Unmarshal(req.Params, &p); err != nil {
			writeError(w, req.ID, -32602, "paramsを解析できません")
			return
		}
		if p.Name != "add_business_days" {
			writeError(w, req.ID, -32602, "不明なツールです: "+p.Name)
			return
		}

		from, err := time.Parse("2006-01-02", p.Arguments.From)
		if err != nil {
			writeError(w, req.ID, -32602, "日付の形式が不正です: "+p.Arguments.From)
			return
		}

		result, skipped := addBusinessDays(from, p.Arguments.Days)

		text := fmt.Sprintf("%s の %d 営業日後は %s です。",
			p.Arguments.From, p.Arguments.Days, result.Format("2006-01-02"))
		if len(skipped) > 0 {
			text += "\n除外した休業日:"
			for _, s := range skipped {
				text += "\n- " + s
			}
		}

		writeResult(w, req.ID, map[string]any{
			"content": []map[string]any{{"type": "text", "text": text}},
		})

	default:
		writeError(w, req.ID, -32601, "未対応のメソッドです: "+req.Method)
	}
}

func writeResult(w http.ResponseWriter, id json.RawMessage, result any) {
	w.Header().Set("Content-Type", "application/json")
	if err := json.NewEncoder(w).Encode(jsonrpcResponse{
		JSONRPC: "2.0", ID: id, Result: result,
	}); err != nil {
		log.Printf("書き込みに失敗しました: %v", err)
	}
}

func writeError(w http.ResponseWriter, id json.RawMessage, code int, msg string) {
	w.Header().Set("Content-Type", "application/json")
	if err := json.NewEncoder(w).Encode(jsonrpcResponse{
		JSONRPC: "2.0", ID: id, Error: &jsonrpcError{Code: code, Message: msg},
	}); err != nil {
		log.Printf("書き込みに失敗しました: %v", err)
	}
}
