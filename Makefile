# MCPサーバーを Lambda(arm64) 向けにビルドして zip にする。
#
#   make build   ... function.zip を作る
#   make clean   ... 生成物を消す
#   make local   ... ローカルで起動する(:8080)
#
# Lambda Web Adapter を使うため、バイナリ名は bootstrap 固定。

BINARY = bootstrap
ZIP    = function.zip

.PHONY: build clean local

build: clean
	GOOS=linux GOARCH=arm64 CGO_ENABLED=0 go build -ldflags="-s -w" -o $(BINARY) .
	zip -q $(ZIP) $(BINARY)
	@echo "できました: $(ZIP)"
	@ls -lh $(ZIP)

clean:
	@rm -f $(BINARY) $(ZIP)

local:
	PORT=8080 go run .
