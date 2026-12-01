---
title: HTTP 服务工程化与 TR-069 ACS 实战
tags: [Go, net/http, TR-069, CWMP, ACS, SOAP, 优雅退出]
status: draft
updated: 2026-12-01
layer: 50-软件开发/54-Go
---

# HTTP 服务工程化与 TR-069 ACS 实战

一句话结论：Go 写常驻网络服务的骨架是“`net/http` + 显式超时 + 每连接 goroutine + `context` 取消 + 结构化日志 + `Shutdown` 优雅退出”；TR-069 ACS 的特殊性只在于它把 SOAP/XML 会话拆成多次 HTTP 请求/响应，并用 session cookie 维持会话。

> 本篇定位：讲 HTTP 服务的工程骨架，并用一个最小 ACS 说明 CWMP 会话怎么落到 Go 代码里。CWMP 协议事实以 TR-069 Issue 1 Amendment 6 为准；TR-098/TR-181 数据模型只讲边界，不展开参数树。

## 目录

- [1 一句话模型](#s1)
- [2 速览](#s2)
- [3 协议到代码的映射](#s3)
- [4 交互/流程](#s4)
- [5 状态机与定时器](#s5)
- [6 设计取舍与边界](#s6)
- [7 与相邻主题的关系](#s7)
- [名词解释](#名词解释)
- [8 参考与关联](#s8)

<a id="s1"></a>
## 1 · 一句话模型

```text
CPE ──HTTP POST(SOAP)──> ACS /acs
ACS ──200 InformResponse / RPC──> CPE
CPE ──POST 空包 / RPC response──> ACS
ACS ──204 No Content──> CPE        （会话结束）
ACS ──GET ConnectionRequestURL──> CPE（反向唤醒，Digest）
```

三个关键认知：

1. **CWMP 的“请求”可以放在 HTTP 响应里**：ACS 下发的 RPC 是 CPE 某个 POST 的 `200 OK` 响应，CPE 的结果又放在下一个 POST 里。
2. **会话由 CPE 发起，ACS 不能直接 push**：ACS 要主动管理设备，只能先发 Connection Request 让 CPE 回连。
3. **每个 ACS RPC 都要跨请求保存状态**：HTTP handler 不能阻塞等 CPE 回复，必须把待下发的 RPC 放进会话队列。

<a id="s2"></a>
## 2 · 速览

| 项 | 内容 |
| --- | --- |
| 服务框架 | `net/http`；`http.Server` 负责超时、keep-alive 和优雅退出 |
| 会话状态 | 内存 `map[sessionID]*Session` + cookie + 30 秒超时 |
| 编解码 | `encoding/xml`；SOAP Body 先取方法名，再二次解码 |
| 并发 | 每请求一个 goroutine；同一会话用 mutex 保护队列 |
| 退出 | `signal.NotifyContext` + `Server.Shutdown` |
| 协议细节 | [10-基础理论/11-网络科学/05-应用层/07-TR-069.md](../../10-基础理论/11-网络科学/05-应用层/07-TR-069.md) |
| 产品运维 | [30-产品与方案/33-CPE/02-TR-069与ACS运维.md](../../30-产品与方案/33-CPE/02-TR-069与ACS运维.md) |

> 正本分工：协议模型在 `10-基础理论`，产品运维在 `30-产品与方案`；本篇只讲 Go 侧怎么实现。

<a id="s3"></a>
## 3 · 协议到代码的映射

### 3.1 会话模型

一个 CWMP 会话不是一次 HTTP 请求，而是由多次 HTTP 请求/响应组成：

```text
CPE POST Inform ──────────────► ACS
CPE ◄──── 200 InformResponse ── ACS   （可带 Set-Cookie）
CPE POST 空 Body ─────────────► ACS
CPE ◄──── 200 GetParameterValues ─ ACS
CPE POST GetParameterValuesResponse ► ACS
CPE ◄──── 204 No Content ────── ACS   （双方都没有后续消息）
```

常见说法“一个会话就是一次 HTTP 请求/响应”，实际是一次会话包含多次事务；完整模型见 [10/07](../../10-基础理论/11-网络科学/05-应用层/07-TR-069.md) §3.1 与 [30/02](../../30-产品与方案/33-CPE/02-TR-069与ACS运维.md) §3.4。ACS 的 RPC 搭在 HTTP 200 响应里，空响应用 204。

### 3.2 代码解析的字段

| 结构 | 代码字段 | 用途 | 边界 |
| --- | --- | --- | --- |
| `Inform` | `DeviceId`（OUI/ProductClass/SerialNumber） | 设备身份 | 三者共同标识设备 |
| `Inform` | `Event[].EventCode` | 会话原因 | 只处理代码关心的几个事件 |
| `Inform` | `ParameterList` | 变更参数 | `4 VALUE CHANGE` 时读 |
| `GetParameterValues` | `ParameterNames` | 读参数 | 参数路径由数据模型决定 |
| `GetParameterValuesResponse` | `ParameterList` | 返回值 + `xsi:type` | 类型要保留，不能全当字符串 |
| `TransferComplete` | `CommandKey` / `FaultStruct` | 文件传输结果 | 200 只代表接受任务 |
| `Fault` | `FaultCode` / `FaultString` | CPE 侧错误 | 9000–9799 未识别按 9001 |

完整字段表见 [10/07](../../10-基础理论/11-网络科学/05-应用层/07-TR-069.md) §3.2；`ParameterValueStruct` 的 `xsi:type` 常见值有 `xsd:string`、`xsd:boolean`、`xsd:unsignedInt`、`xsd:dateTime`。

### 3.3 代码用到的事件码

| 事件码 | 代码动作 |
| --- | --- |
| `0 BOOTSTRAP` / `1 BOOT` | 建会话，检查版本/配置 |
| `4 VALUE CHANGE` | 读 `ParameterList` 更新状态 |
| `6 CONNECTION REQUEST` | 下发排队任务 |
| `7 TRANSFER COMPLETE` | 处理 `TransferComplete` |

完整事件表见 [30/02](../../30-产品与方案/33-CPE/02-TR-069与ACS运维.md) §3.3；`5 KICKED` 已废弃，不要依赖。

### 3.4 代码用到的 RPC 与 HTTP 状态

| 方向 | 方法/状态 | 代码里的位置 |
| --- | --- | --- |
| CPE→ACS | `Inform` | `ServeHTTP` 的 `name == "Inform"` 分支 |
| ACS→CPE | `InformResponse` | `onInform` 的 `writeSOAP` |
| ACS→CPE | `GetParameterValues` | `onInform` 入队的第一条 RPC |
| CPE→ACS | `GetParameterValuesResponse` | `onResult` |
| CPE→ACS | `TransferComplete` | `onCPERequest` |
| ACS→CPE | `200` | 响应体含 SOAP payload |
| ACS→CPE | `204` | 空响应，会话结束 |
| ACS→CPE | `400` | XML 不合法、会话过期 |
| ACS→CPE | `401` | 认证挑战 |

完整 RPC 清单见 [10/07](../../10-基础理论/11-网络科学/05-应用层/07-TR-069.md) §3.3；HTTP 状态边界见 [10/07](../../10-基础理论/11-网络科学/05-应用层/07-TR-069.md) §3.1 与 [30/02](../../30-产品与方案/33-CPE/02-TR-069与ACS运维.md) §3.4。

### 3.5 Fault 与数据模型

代码只用到三个错误码：`8000` 方法不支持、`8003` 参数无效、`9001` 请求被拒绝；完整码表见 [TR-069 Table 87/88](https://www.broadband-forum.org/pdfs/tr-069-1-6-0.pdf)。数据模型（TR-098/TR-181）不在本篇展开，参数路径按 [10/07](../../10-基础理论/11-网络科学/05-应用层/07-TR-069.md) §4.3 和 [30/02](../../30-产品与方案/33-CPE/02-TR-069与ACS运维.md) §3.2 处理。

<a id="s4"></a>
## 4 · 交互/流程

完整的 CPE/ACS 时序见 [30/02](../../30-产品与方案/33-CPE/02-TR-069与ACS运维.md) 的图 03；本篇不重复画协议时序，只画 Handler 的分流。

### 4.1 正常会话

1. CPE POST Inform；ACS 认证、建会话、`Set-Cookie`，返回 200 InformResponse。
2. CPE 没有更多请求时发空 POST；ACS 有待下发 RPC 就回 200 + RPC。
3. CPE 在下一个 POST 带回结果；ACS 继续下发或回 204。
4. CPE 收到 204 后关闭 TCP，会话结束。

约束：一个会话只能有一个 Inform；CPE 应保持 TCP 连接，若被干净关闭则在新连接上继续；会话超时不少于 30 秒。详见 [10/07](../../10-基础理论/11-网络科学/05-应用层/07-TR-069.md) §3.1。

### 4.2 Connection Request

1. ACS 从之前的 Inform 拿到 `ConnectionRequestURL`。
2. ACS 发 HTTP GET（Digest），CPE 回 200/204。
3. CPE 在 30 秒内发起新会话，Inform 带 `6 CONNECTION REQUEST`。

CPE 已在会话中时回 503 或等当前会话结束；CR 只负责唤醒，任务在随后的会话里下发。详见 [10/07](../../10-基础理论/11-网络科学/05-应用层/07-TR-069.md) §3.4。

### 4.3 异常分支

| 现象 | 优先检查 | 处理 |
| --- | --- | --- |
| 空 Body 但没有会话 | cookie 丢失/过期 | HTTP 400，删除会话 |
| XML 不合法 | SOAP 命名空间/编码 | HTTP 400，不带 SOAP |
| 401 循环 | Basic/Digest 与 TLS 是否匹配 | 无 TLS 用 Digest；CR 必须 Digest |
| 会话卡在第一个 RPC | ACS 是否把 RPC 放进 HTTP 响应 | CWMP 没有独立推送 |
| Connection Request 失败 | URL/端口/认证/NAT | 等周期 Inform 或做可达性方案 |
| RPC 返回 9001 | 参数路径/权限/状态 | 修正请求，不要盲目重试 |

产品侧的失败分流见 [30/02](../../30-产品与方案/33-CPE/02-TR-069与ACS运维.md) §4.5。

### 4.4 Handler 处理流程

![图 07 · ACS 请求分流：先看 Body，再看会话状态](images/图07-ACS请求分流.svg)

**读图**：`ServeHTTP` 先认证、限 body，然后按 Body 的第一个元素分流：空 Body 走“下发下一条 RPC 或 204”，Inform 建会话，`*Response` 记录结果，`Fault` 记录错误，CPE 发起的 RPC 先回它自己的 Response。分流不依赖 `SOAPAction`。

> 图源：`images/图07-ACS请求分流.svg`

| 输入 | 判定 | 动作 | HTTP 状态 |
| --- | --- | --- | --- |
| 空 Body | CPE 没有更多请求 | 有待下发 RPC 则返回 RPC，否则结束会话 | 200 / 204 |
| Body 第一个元素是 `Inform` | 会话开始 | 认证、建会话、设置 cookie、排队任务、回 `InformResponse` | 200 |
| Body 是 `*Response` | 上一条 RPC 的结果 | 记录结果，继续下发或结束 | 200 / 204 |
| Body 是 `Fault` | CPE 报错 | 记录/告警，决定继续或终止 | 200 / 204 / 400 |
| Body 是 CPE 发起的 RPC | 如 `TransferComplete` | 回对应 Response，任务队列留到下一个 POST | 200 |
| XML 不合法 / 会话过期 | 协议违规 | 终止会话 | 400 |

### 4.5 最小实现

下面的代码是一个可读骨架，不是生产级 ACS：省略了数据库、任务调度、Digest 服务端、指标和多租户。它足以说明会话状态怎么在 Go 里落地。

代码片段按包拆分，省略了 `import`；`rand` 指 `crypto/rand`，`hex` 指 `encoding/hex`，`subtle` 指 `crypto/subtle`。

| 路径 | 职责 |
| --- | --- |
| `cmd/acs/main.go` | 启动 HTTP 服务、超时配置、信号与优雅退出 |
| `internal/cwmp/message.go` | SOAP/XML 消息类型与命名空间常量 |
| `internal/cwmp/server.go` | Handler、请求分流、RPC 下发 |
| `internal/cwmp/session.go` | 会话对象、队列与清理 |
| `internal/cwmp/connection_request.go` | 反向唤醒 CPE |

#### 4.5.1 启动、超时与优雅退出

```go
func main() {
    ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
    defer stop()

    srv := &http.Server{
        Addr:              ":7547",
        Handler:           cwmp.NewHandler("acs", "change-me"), // 示例凭据；生产从配置/密钥注入
        ReadHeaderTimeout: 5 * time.Second,
        ReadTimeout:       30 * time.Second,
        WriteTimeout:      30 * time.Second,
        IdleTimeout:       60 * time.Second,
    }

    go func() {
        if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
            slog.Error("listen", "err", err)
            stop()
        }
    }()

    <-ctx.Done()
    shutCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
    defer cancel()
    if err := srv.Shutdown(shutCtx); err != nil {
        slog.Error("shutdown", "err", err)
    }
}
```

四个超时要分清：`ReadHeaderTimeout` 防慢速 header，`ReadTimeout` 限制单次请求读取，`WriteTimeout` 限制响应写出，`IdleTimeout` 控制 keep-alive 空闲连接。它们都不是 CWMP 的会话超时。

#### 4.5.2 SOAP 解码：先拿方法名，再二次解码

```go
type Envelope struct {
    XMLName xml.Name
    Body    struct {
        Inner []byte `xml:",innerxml"`
    } `xml:"Body"`
}

func splitEnvelope(raw []byte) (string, []byte, error) {
    var env Envelope
    if err := xml.Unmarshal(raw, &env); err != nil {
        return "", nil, err
    }
    dec := xml.NewDecoder(bytes.NewReader(env.Body.Inner))
    for {
        tok, err := dec.Token()
        if err != nil {
            return "", nil, err
        }
        if se, ok := tok.(xml.StartElement); ok {
            return se.Name.Local, env.Body.Inner, nil
        }
    }
}
```

`xml:"Body"` 不带命名空间时按本地名匹配，因此能兼容 `soap:Body`、`SOAP-ENV:Body` 等不同前缀；具体方法再用 `xml.Unmarshal` 解码到强类型结构体。

#### 4.5.3 消息类型

```go
type Inform struct {
    DeviceID     DeviceID         `xml:"DeviceId"`
    Events       []Event          `xml:"Event"`
    MaxEnvelopes int              `xml:"MaxEnvelopes"`
    CurrentTime  string           `xml:"CurrentTime"`
    RetryCount   int              `xml:"RetryCount"`
    Parameters   []ParameterValue `xml:"ParameterList>ParameterValueStruct"`
}

type DeviceID struct {
    Manufacturer string `xml:"Manufacturer"`
    OUI          string `xml:"OUI"`
    ProductClass string `xml:"ProductClass"`
    SerialNumber string `xml:"SerialNumber"`
}

type Event struct {
    EventCode  string `xml:"EventCode"`
    CommandKey string `xml:"CommandKey"`
}

type ParameterValue struct {
    Name  string `xml:"Name"`
    Value struct {
        Type string `xml:"http://www.w3.org/2001/XMLSchema-instance type,attr"`
        Text string `xml:",chardata"`
    } `xml:"Value"`
}

type InformResponse struct {
    XMLName      xml.Name `xml:"urn:dslforum-org:cwmp-1-2 InformResponse"`
    MaxEnvelopes int      `xml:"MaxEnvelopes"`
}

type GetParameterValues struct {
    XMLName        xml.Name `xml:"urn:dslforum-org:cwmp-1-2 GetParameterValues"`
    ParameterNames []string `xml:"ParameterNames>string"`
}

type GetParameterValuesResponse struct {
    Values []ParameterValue `xml:"ParameterList>ParameterValueStruct"`
}

type TransferComplete struct {
    CommandKey  string `xml:"CommandKey"`
    FaultCode   int    `xml:"FaultStruct>FaultCode"`
    FaultString string `xml:"FaultStruct>FaultString"`
}

type TransferCompleteResponse struct {
    XMLName xml.Name `xml:"urn:dslforum-org:cwmp-1-2 TransferCompleteResponse"`
}
```

命名空间用常量集中管理，但消息结构体的命名空间写在 `xml` tag 里：`nsSoap`/`nsCWMP` 只用于手工拼 envelope 和 Fault。要支持 CWMP 1.0/1.1，需要按协商版本生成 `xml.Name` 或替换 tag，不能只改常量。

```go
const (
    nsSoap = "http://schemas.xmlsoap.org/soap/envelope/"
    nsCWMP = "urn:dslforum-org:cwmp-1-2" // 1.2–1.4；1.0/1.1 需按协商版本替换
)
```

#### 4.5.4 Handler 与会话状态

```go
type Handler struct {
    mu       sync.Mutex
    sessions map[string]*Session
    user     string
    pass     string
}

func (h *Handler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
    if r.Method != http.MethodPost {
        http.Error(w, "POST required", http.StatusMethodNotAllowed)
        return
    }
    if !h.authorized(r) {
        w.Header().Set("WWW-Authenticate", `Basic realm="cwmp"`)
        http.Error(w, "unauthorized", http.StatusUnauthorized)
        return
    }

    raw, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 1<<20))
    if err != nil {
        http.Error(w, "body too large", http.StatusRequestEntityTooLarge)
        return
    }
    if len(bytes.TrimSpace(raw)) == 0 {
        sess := h.session(r)
        if sess == nil {
            http.Error(w, "no session", http.StatusBadRequest)
            return
        }
        h.next(w, sess)
        return
    }

    name, inner, err := splitEnvelope(raw)
    if err != nil {
        http.Error(w, "bad xml", http.StatusBadRequest)
        return
    }

    if name == "Inform" {
        var in Inform
        if err := xml.Unmarshal(inner, &in); err != nil {
            http.Error(w, "bad inform", http.StatusBadRequest)
            return
        }
        h.onInform(w, r, &in)
        return
    }

    sess := h.session(r)
    if sess == nil {
        http.Error(w, "no session", http.StatusBadRequest)
        return
    }
    switch {
    case name == "Fault":
        h.onFault(w, sess, inner)
    case strings.HasSuffix(name, "Response"):
        h.onResult(w, sess, name, inner)
    default:
        h.onCPERequest(w, sess, name, inner)
    }
}
```

`onInform` 建立会话、设置 cookie，并把第一条任务入队：

```go
func (h *Handler) onInform(w http.ResponseWriter, r *http.Request, in *Inform) {
    sess := h.newSession(in) // 示例固定 30 秒；生产从 SessionTimeout Header 取，且不小于 30 秒
    http.SetCookie(w, &http.Cookie{
        Name:     "CWMP_SESSION",
        Value:    sess.ID,
        Path:     "/",
        HttpOnly: true,
        Secure:   r.TLS != nil,
    })

    sess.Enqueue(&GetParameterValues{
        ParameterNames: []string{
            "Device.DeviceInfo.SoftwareVersion",
            "Device.ManagementServer.PeriodicInformInterval",
        },
    })

    h.writeSOAP(w, &InformResponse{MaxEnvelopes: 1})
}
```

会话对象和队列：

```go
type Session struct {
    ID      string
    CPE     string
    Timeout time.Duration

    mu       sync.Mutex
    queue    []any
    lastSeen time.Time
}

func (s *Session) Enqueue(rpc any) {
    s.mu.Lock()
    s.queue = append(s.queue, rpc)
    s.mu.Unlock()
}

func (s *Session) Pop() (any, bool) {
    s.mu.Lock()
    defer s.mu.Unlock()
    if len(s.queue) == 0 {
        return nil, false
    }
    rpc := s.queue[0]
    s.queue = s.queue[1:]
    return rpc, true
}
```

`Pop` 用切片头移动，短会话没问题；长队列应改成环形缓冲或索引，避免底层数组一直增长。

推进会话的两个函数：

```go
func (h *Handler) next(w http.ResponseWriter, sess *Session) {
    rpc, ok := sess.Pop()
    if !ok {
        w.WriteHeader(http.StatusNoContent)
        h.drop(sess.ID)
        return
    }
    h.writeSOAP(w, rpc)
}

func (h *Handler) onResult(w http.ResponseWriter, sess *Session, name string, inner []byte) {
    switch name {
    case "GetParameterValuesResponse":
        var resp GetParameterValuesResponse
        if err := xml.Unmarshal(inner, &resp); err != nil {
            h.writeFault(w, 8003, "invalid arguments")
            return
        }
        for _, p := range resp.Values {
            // 生产环境不要把完整参数值写日志，可能有敏感信息；这里只记名字和长度。
            slog.Info("parameter", "cpe", sess.CPE, "name", p.Name, "bytes", len(p.Value.Text))
        }
    default:
        slog.Info("rpc result", "cpe", sess.CPE, "method", name)
    }
    h.next(w, sess)
}
```

CPE 发起的 RPC 要先回它自己的 Response，再等下一个 POST 下发 ACS 任务：

```go
func (h *Handler) onCPERequest(w http.ResponseWriter, sess *Session, name string, inner []byte) {
    switch name {
    case "TransferComplete":
        var tc TransferComplete
        if err := xml.Unmarshal(inner, &tc); err != nil {
            h.writeFault(w, 8003, "invalid arguments")
            return
        }
        slog.Info("transfer complete", "cpe", sess.CPE,
            "command", tc.CommandKey, "fault", tc.FaultCode)
        h.writeSOAP(w, &TransferCompleteResponse{})
    default:
        h.writeFault(w, 8000, "method not supported")
    }
}
```

CPE 报错时先解析 Fault，再决定继续还是终止：

```go
func (h *Handler) onFault(w http.ResponseWriter, sess *Session, inner []byte) {
    var f struct {
        Detail struct {
            Fault struct {
                FaultCode   int    `xml:"FaultCode"`
                FaultString string `xml:"FaultString"`
            } `xml:"Fault"`
        } `xml:"detail"`
    }
    if err := xml.Unmarshal(inner, &f); err != nil {
        h.writeFault(w, 8003, "invalid fault")
        return
    }
    slog.Warn("cpe fault", "cpe", sess.CPE,
        "code", f.Detail.Fault.FaultCode, "msg", f.Detail.Fault.FaultString)
    h.next(w, sess)
}
```

SOAP 响应的封装（示例省略 SOAP Header 的 `ID` 回显，生产实现要原样带回）：

```go
func (h *Handler) writeSOAP(w http.ResponseWriter, payload any) {
    body, err := xml.Marshal(payload)
    if err != nil {
        http.Error(w, "marshal", http.StatusInternalServerError)
        return
    }
    w.Header().Set("Content-Type", `text/xml; charset="utf-8"`)
    w.WriteHeader(http.StatusOK)
    io.WriteString(w, `<?xml version="1.0" encoding="UTF-8"?>`)
    io.WriteString(w, `<soap:Envelope xmlns:soap="`+nsSoap+`"><soap:Body>`)
    _, _ = w.Write(body)
    io.WriteString(w, `</soap:Body></soap:Envelope>`)
}

func (h *Handler) writeFault(w http.ResponseWriter, code int, msg string) {
    var b bytes.Buffer
    _ = xml.EscapeText(&b, []byte(msg))
    faultType := "soap:Server"
    if code == 8003 {
        faultType = "soap:Client" // 8003 Invalid arguments 属于客户端错误
    }
    w.Header().Set("Content-Type", `text/xml; charset="utf-8"`)
    w.WriteHeader(http.StatusOK)
    fmt.Fprintf(w, `<?xml version="1.0" encoding="UTF-8"?>
<soap:Envelope xmlns:soap="%s" xmlns:cwmp="%s">
  <soap:Body>
    <soap:Fault>
      <faultcode>%s</faultcode>
      <faultstring>%s</faultstring>
      <detail>
        <cwmp:Fault>
          <FaultCode>%d</FaultCode>
          <FaultString>%s</FaultString>
        </cwmp:Fault>
      </detail>
    </soap:Fault>
  </soap:Body>
</soap:Envelope>`, nsSoap, nsCWMP, faultType, b.String(), code, b.String())
}
```

会话创建、查找和清理：

```go
func NewHandler(user, pass string) *Handler {
    h := &Handler{
        sessions: make(map[string]*Session),
        user:     user,
        pass:     pass,
    }
    go h.janitor()
    return h
}

func (h *Handler) janitor() {
    t := time.NewTicker(10 * time.Second)
    defer t.Stop()
    for range t.C {
        now := time.Now()
        h.mu.Lock()
        for id, s := range h.sessions {
            if now.Sub(s.lastSeen) > s.Timeout {
                delete(h.sessions, id)
            }
        }
        h.mu.Unlock()
    }
}

func (h *Handler) newSession(in *Inform) *Session {
    id := randomID()
    s := &Session{
        ID:       id,
        CPE:      in.DeviceID.OUI + ":" + in.DeviceID.ProductClass + ":" + in.DeviceID.SerialNumber,
        Timeout:  30 * time.Second,
        lastSeen: time.Now(),
    }
    h.mu.Lock()
    h.sessions[id] = s
    h.mu.Unlock()
    return s
}

func (h *Handler) session(r *http.Request) *Session {
    c, err := r.Cookie("CWMP_SESSION")
    if err != nil {
        return nil
    }
    h.mu.Lock()
    defer h.mu.Unlock()
    s := h.sessions[c.Value]
    if s == nil || time.Since(s.lastSeen) > s.Timeout {
        delete(h.sessions, c.Value)
        return nil
    }
    s.lastSeen = time.Now()
    return s
}

func (h *Handler) drop(id string) {
    h.mu.Lock()
    delete(h.sessions, id)
    h.mu.Unlock()
}

func randomID() string {
    var b [16]byte
    if _, err := rand.Read(b[:]); err != nil {
        panic(err) // 系统随机源不可用时无法安全生成会话 ID
    }
    return hex.EncodeToString(b[:])
}
```

认证只做常量时间比较，示例用 Basic；生产环境无 TLS 时必须换成 Digest：

```go
func (h *Handler) authorized(r *http.Request) bool {
    user, pass, ok := r.BasicAuth()
    if !ok {
        return false
    }
    return subtle.ConstantTimeCompare([]byte(user), []byte(h.user)) == 1 &&
        subtle.ConstantTimeCompare([]byte(pass), []byte(h.pass)) == 1
}
```

#### 4.5.5 Connection Request

```go
func (h *Handler) ConnectionRequest(ctx context.Context, crURL string) error {
    req, err := http.NewRequestWithContext(ctx, http.MethodGet, crURL, nil)
    if err != nil {
        return err
    }
    // 规范要求 Digest；标准库没有客户端 Digest，这里用 Basic 仅作骨架。
    req.SetBasicAuth(h.user, h.pass)

    client := &http.Client{Timeout: 10 * time.Second}
    resp, err := client.Do(req)
    if err != nil {
        return err
    }
    defer resp.Body.Close()
    _, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 1024))

    if resp.StatusCode != http.StatusOK && resp.StatusCode != http.StatusNoContent {
        return fmt.Errorf("connection request: %s", resp.Status)
    }
    return nil
}
```

`crURL` 来自 CPE 上报，属于不可信输入：生产环境要限制 scheme、端口和可达地址，防止 ACS 被当成 SSRF 跳板；同时要做速率限制，避免把 CPE 打挂。

<a id="s5"></a>
## 5 · 状态机与定时器

![图 08 · ACS 会话状态：Inform 建会话，空 POST 推进，204 结束](images/图08-ACS会话状态.svg)

**读图**：`Idle` 收到 Inform 进入 `InSession`；空 POST 时如果有待下发 RPC 进入 `SendingRPC`，CPE 回结果后回到 `InSession`；没有后续任务就发 204 进入 `Closed`。任何阶段超过会话超时都进入 `Expired`，ACS 回 400。状态由 HTTP 请求驱动，不是后台线程主动推进。

> 图源：`images/图08-ACS会话状态.svg`

| 状态 | 进入条件 | 收到什么 | 动作 | 退出 |
| --- | --- | --- | --- | --- |
| `Idle` | 没有活跃会话 | `POST Inform` | 认证、建会话、回 `InformResponse` | `InSession` |
| `InSession` | InformResponse 已发 | 空 POST | 有 RPC 则下发，否则 204 | `SendingRPC` / `Closed` |
| `SendingRPC` | 已下发 RPC | `POST *Response` 或 `Fault` | 记录结果，继续下发或 204 | `InSession` / `Closed` |
| `Closed` | 已发 204 | — | 删除会话，CPE 关连接 | — |
| `Expired` | 超过会话超时 | 任意 POST | 回 400，删除会话 | — |

上图把 `SendingRPC` 画成 `InSession` 与 `Closed` 之间的中间状态，它不是后台线程推进的独立阶段。

定时器分三层：

| 定时器 | 归属 | 典型值 | 说明 |
| --- | --- | --- | --- |
| CWMP 会话超时 | ACS/CPE | ≥30 秒 | 每次收到 POST 续期；超时回 400 |
| Connection Request 等待 | ACS | 30 秒 | 发出 CR 后等 `6 CONNECTION REQUEST` Inform |
| HTTP 读/写/空闲超时 | `http.Server` | 5–60 秒 | 保护单次 HTTP 交互，不等于会话超时 |
| CPE 会话重试 | CPE | 规范 §3.2.1.1 | ACS 侧只观测 `RetryCount`，不替 CPE 重试 |

一个 CPE 同一时间只能有一个 CWMP 会话。生产实现要按 OUI/ProductClass/SerialNumber 建索引，防止并发 Inform 创建出两个会话。

<a id="s6"></a>
## 6 · 设计取舍与边界

- **为什么用内存会话**：单实例、短会话，`map` + mutex 足够；代价是多实例部署需要共享存储或按 CPE 做一致性哈希。
- **为什么把 RPC 放进 HTTP 响应**：CPE 在 NAT 后，ACS 无法直连；会话由 CPE 发起，ACS 只能搭响应。协议动机见 [10/07](../../10-基础理论/11-网络科学/05-应用层/07-TR-069.md) §6.1。
- **为什么队列要有上限**：每个 CPE 的待下发任务无界增长会吃内存；队列满时拒绝新任务，形成背压。
- **为什么 cookie 用随机 ID**：不把序列号写进 cookie，避免可猜测和隐私泄漏；cookie 只在会话内有效。
- **为什么超时要分层**：HTTP 读写超时保护单次交互，CWMP 会话超时保护整个会话；混用会让长会话被误杀。
- **安全边界**：TLS、Digest、常量时间比较、body 上限、`ConnectionRequestURL` 的 SSRF 防护、日志脱敏。
- **可观测性**：按 OUI/ProductClass/SerialNumber、事件码、fault 码打日志和指标；pprof 只开管理端口。
- **测试**：`httptest` 写 CPE 模拟器，按协议时序发请求；golden XML 固定报文；`go test -race`；XML 解析 fuzz。
- **不适用**：多租户、大规模设备、任务编排和审计需要数据库/消息队列/独立调度器；本篇只是骨架。
- **常见误判**：
  - “ACS 可以随时 push”——不行，必须等会话或先发 CR；
  - “HTTP 200 就代表 RPC 成功”——200 只是传输成功；
  - “204 是错误”——204 是正常结束；
  - “cookie 可以长期保存”——session cookie 在会话结束时丢弃。

<a id="s7"></a>
## 7 · 与相邻主题的关系

| 相邻对象 | 关系 |
| --- | --- |
| [10-基础理论/11-网络科学/05-应用层/07-TR-069.md](../../10-基础理论/11-网络科学/05-应用层/07-TR-069.md) | 协议正本：会话、Inform、CR、RPC、参数树 |
| [30-产品与方案/33-CPE/02-TR-069与ACS运维.md](../../30-产品与方案/33-CPE/02-TR-069与ACS运维.md) | 产品正本：CPE 侧运维、升级、失败分流 |
| [00-Go语言模型与工具链](./00-Go语言模型与工具链.md) | 交叉编译 ACS、单文件部署 |
| [01-类型系统与接口](./01-类型系统与接口.md) | 结构体标签、XML 解码 |
| [02-并发模型与调度](./02-并发模型与调度.md) | 每请求 goroutine、context、超时 |
| [03-内存管理与GC](./03-内存管理与GC.md) | 请求体限制、会话内存、pprof |
| [20-平台与系统/22-OpenWrt](../../20-平台与系统/22-OpenWrt/00-学习地图.md) | CPE 侧运行环境 |

一句话边界：本篇讲“用 Go 写一个能跑通 CWMP 会话的 ACS 骨架”，协议细节和产品流程看上面两个正本。

## 名词解释

> 缩写给出英文全称；非缩写用“—”表示。

| 术语 | 英文全称 | 解释 |
| --- | --- | --- |
| CWMP | CPE WAN Management Protocol | TR-069 定义的 CPE 广域网管理协议。 |
| TR-069 | Technical Report 069 | Broadband Forum 的 CPE 管理规范。 |
| ACS | Auto Configuration Server | 自动配置服务器。 |
| CPE | Customer Premises Equipment | 客户侧设备。 |
| SOAP | Simple Object Access Protocol | 基于 XML 的远程调用协议。 |
| RPC | Remote Procedure Call | 远程过程调用。 |
| Inform | — | CPE 发起会话时发送的第一个 RPC。 |
| Connection Request | — | ACS 通过 HTTP GET 唤醒 CPE 的机制。 |
| Session Cookie | — | ACS 用来关联同一会话的 HTTP cookie。 |
| OUI | Organizationally Unique Identifier | 厂商唯一标识。 |
| Fault | — | SOAP 层的错误响应，带数字错误码。 |
| NAT | Network Address Translation | 网络地址转换。 |
| SSRF | Server-Side Request Forgery | 服务端请求伪造。 |
| Graceful Shutdown | — | 优雅退出：停止接收新请求并等待活跃请求结束。 |
| pprof | — | Go 的性能剖析工具。 |
| slog | Structured Logging | Go 标准库的结构化日志包。 |

<a id="s8"></a>
## 8 · 参考与关联

**标准与官方文档**

- TR-069 Issue 1 Amendment 6（CWMP 1.4）：<https://www.broadband-forum.org/pdfs/tr-069-1-6-0.pdf>
- Go `net/http`：<https://pkg.go.dev/net/http>
- Go `encoding/xml`：<https://pkg.go.dev/encoding/xml>
- Go `log/slog`：<https://pkg.go.dev/log/slog>

**关联**

- [10-基础理论/11-网络科学/05-应用层/07-TR-069.md](../../10-基础理论/11-网络科学/05-应用层/07-TR-069.md)
- [30-产品与方案/33-CPE/02-TR-069与ACS运维.md](../../30-产品与方案/33-CPE/02-TR-069与ACS运维.md)
- [00-Go语言模型与工具链](./00-Go语言模型与工具链.md)
- [01-类型系统与接口](./01-类型系统与接口.md)
- [02-并发模型与调度](./02-并发模型与调度.md)
- [03-内存管理与GC](./03-内存管理与GC.md)

---

> **本篇定位**：把 Go 的 HTTP 服务骨架和 TR-069 ACS 的会话模型对上，给出可运行的最小结构。
> **素材来源**：TR-069 Issue 1 Amendment 6（Broadband Forum，2018-03，访问 2026-12-01）；Go `net/http`、`encoding/xml` 文档（访问 2026-12-01）；站内正本 [10/07](../../10-基础理论/11-网络科学/05-应用层/07-TR-069.md) 与 [30/02](../../30-产品与方案/33-CPE/02-TR-069与ACS运维.md)（访问 2026-12-01）。
> **待验证**：不同 CPE 对 cookie、redirect、压缩和 Digest 的实现差异较大，需用目标设备做互操作测试；示例代码省略了生产级 Digest 服务端、持久化和限流，不能直接上现网。
