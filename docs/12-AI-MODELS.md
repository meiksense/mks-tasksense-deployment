# AI features on an internal model

Optional, and off unless you configure them. Everything else in TaskSense works
without them. Applies to **TaskSense 1.1.0** and later; nothing here changed
from the previous version (Node.js + MongoDB), and a provider connected there
carries over with its key as long as `STORAGE_SECRET` is the previous version's
value
([08-UPGRADE](08-UPGRADE.md#storage_secret-carries-over)).

**No data leaves your network.** You point the product at a model endpoint you
host; nothing is sent to us or to any model vendor. Prompts contain task text
(titles, descriptions, comments that are not internal); they do not contain
credentials or attachments.

---

## What they do

| Feature | What happens |
| --- | --- |
| **Ask Tilo** — the AI chat | A person asks Tilo, in the corner of every page, to find work, create and update tasks, epics and pages, move or assign them. Tilo runs TaskSense's own actions **as that person, with that person's access**, and asks before it changes anything |
| Summarise a document | One request to the model, one answer |
| Break a task into subtasks | Same |
| Triage incoming work | Same |
| Create with AI, the board filters' AI tab | Same |

The chat's "tools" are TaskSense's own operations — search, read a task, create
a task, update a page — the same ones the web interface calls, checked by the
same permissions. The model never runs a command, never touches the file
system, and never calls anything but the endpoint you configured. What it may
do is set in **Admin → AI → What Tilo may do**: reading, writing and deleting
each off, asked first, or (not for deleting) automatic. Every message and every
action is in the AI audit there, with who confirmed it.

> **Agents are not available in 1.1.0.** The Agents tab shows "Soon"; its
> dispatcher stays off unless `AGENT_DISPATCHER=on`. Tool-using execution
> (`AGENT_EXECUTOR`) is unchanged: `off` is the only supported value.

---

## Connecting a model

Any OpenAI-compatible `/v1/chat/completions` endpoint works — vLLM, Ollama,
LM Studio, LiteLLM, or a gateway you already run. The chat needs a model that
supports **tool calling** (function calling) on that endpoint; the one-shot
features above do not.

### 1. Let the server reach it

Outbound requests to private addresses are refused by default, and your model
server is on one. Allow it by name; if your CA issued its certificate, put the
CA file in `compose/certs/` (Helm: `certs.*`) — every PEM there is trusted
([17-ENVIRONMENT](17-ENVIRONMENT.md#7-trusting-your-certificate-authority)):

```dotenv
EGRESS_ALLOWLIST=llm-gateway.corp.internal
AGENT_EXECUTOR=off                         # always
```

```bash
docker compose -f compose/docker-compose.yml up -d
```

Open the firewall from the TaskSense host to the gateway as well
([18-PRE-INSTALL-CHECKLIST](18-PRE-INSTALL-CHECKLIST.md#2-firewall-matrix), O6).
On Kubernetes, with `networkPolicy.enabled`, add the gateway's range to
`networkPolicy.egressCIDRs`, or route through your forward proxy with
`HTTPS_PROXY` / `NO_PROXY` in `extraEnv`. With `assistant.enabled` the chat's
own pods make these requests too; they share the release's policy.

### 2. Add the connection

In **Admin → AI → Company AI connections** (administrators):

1. Open **Custom gateway** (`openai-compatible`) — or **Local model**
   (`local`) for an Ollama, LM Studio or vLLM server.
2. Base URL: `https://llm-gateway.corp.internal/v1`
3. API key: whatever your endpoint expects, or a placeholder if it expects
   none. It is encrypted at rest with `STORAGE_SECRET` and never returned by
   the API. Saving asks the administrator to confirm who they are.
4. Default model: the name your endpoint serves.
5. **Test the connection** — it lists the models the endpoint offers.
6. **Offer in the Tilo chat**: people see it in the chat's model picker as
   *Company (name)*; pick which models they may choose. **Use for the other
   AI features** makes it the one the one-shot features above use.

Expected: the test answers within a few seconds. A base URL on a private
address that is not in `EGRESS_ALLOWLIST` is refused when you save it.

The other kinds on that screen — Anthropic, OpenAI, Gemini — are cloud
services. An on-premise installation that must keep its data inside the
network does not use them, and leaves **Personal AI keys** (people adding
their own key in Profile → My AI keys) off, which is the default.

Do **not** set `ANTHROPIC_API_KEY` in `.env` for an on-premise installation: it is a
server-wide fallback for a cloud provider. Connect your gateway as above, where
the key is encrypted.

### 3. Limits

Admin → AI sets the chat's daily token budget for the workspace and for each
person, messages a minute, and the tool steps in one answer; **Today's usage**
shows where the tokens went. Conversations are kept 90 days by default, the
audit a year.

---

## Where the chat runs

| Topology | Where |
| --- | --- |
| Compose | In the `app` process. Nothing to configure: the load balancer of the replicas profile and the host proxy examples already pass the chat's answers through unbuffered |
| Helm, `assistant.enabled: false` (default) | In the API pods. The chart's `<release>-assistant` Ingress still sends `/api/v1/assistant` with buffering off |
| Helm, `assistant.enabled: true` | In pods of their own (`WORKER_ROLE=assistant`): the Ingress or the OpenShift Route sends `/api/v1/assistant` there, so long answers never hold the API's connections. They serve no other traffic and run no background work |

Behind your own reverse proxy, turn response buffering off for
`/api/v1/assistant/` (nginx: `proxy_buffering off`; the server also sends
`X-Accel-Buffering: no`) and allow a read timeout of at least 15 minutes —
`examples/nginx.conf` does both.

---

## Running a model

### vLLM, with a GPU

```bash
docker run -d --name vllm --gpus all -p 8000:8000 \
  -v /models:/models \
  vllm/vllm-openai:<pinned version> \
  --model /models/Qwen2.5-14B-Instruct --served-model-name tasksense
```

| Model size | GPU memory | Good for |
| --- | --- | --- |
| 7–8B | 16 GB | Summaries, decomposition |
| 14B | 32 GB | The above, noticeably better; triage |
| 32B+ | 80 GB | The best drafts for agent work |

### Ollama, without one

```bash
docker run -d --name ollama -p 11434:11434 -v ollama:/root/.ollama ollama/ollama
docker exec ollama ollama pull qwen2.5:7b
```

Base URL: `http://ollama.corp.internal:11434/v1`

CPU inference is slow — tens of seconds per summary. Fine for evaluating
whether the features are worth a GPU; frustrating as a daily tool.

### Air-gapped

Download the model weights where you have internet, carry them in, and point
`--model` at the local path. Neither vLLM nor Ollama needs the internet once the
weights are present. Mirror their images like the TaskSense image.

---

## Without a model

Nothing breaks. The chat is not offered — Tilo shows Support alone, and tells an
administrator where to connect a model. The one-shot AI surfaces stay
available and fall back to deterministic behaviour — summaries become extracts, decomposition becomes a template. It is
plainly less useful, and honest about being so. The log says so once at
startup: `No ANTHROPIC_API_KEY — agents run in heuristic (offline) mode unless
a workspace connects a provider` — expected on-premise, not an error.

To switch the AI features off completely: turn off **AI chat in Tilo** and
disconnect the connections in Admin → AI.

---

## Troubleshooting

| Symptom | Cause | Fix |
| --- | --- | --- |
| "Test" or save fails with `… is on a private or link-local network. Add it to EGRESS_ALLOWLIST …` | The host is not in `EGRESS_ALLOWLIST` | Add it, `up -d` |
| "Test" fails with a certificate error (`x509: certificate signed by unknown authority`) | The gateway's certificate is from your CA | Put the CA file in `compose/certs/` (Helm: `certs.*`), `up -d` |
| Tilo shows only Support | No connection is offered in the chat, the chat is off, or the person's role is not allowed | Admin → AI: **Offer in the Tilo chat**, **AI chat in Tilo**, **Who may chat** |
| The chat answers but never acts, or says the model cannot use tools | The model or endpoint has no tool calling | A model that supports it (most current instruction-tuned models served by vLLM with tool parsing, or a gateway that passes `tools` through) |
| The chat's answer appears all at once, or stops after a minute | A proxy buffers `/api/v1/assistant/` or times it out | Buffering off and a read timeout of 15 minutes or more for that path |
| Very slow | CPU inference, or a model too large for the GPU | A GPU, or a smaller model |
| Malformed-response errors | The model is too small to hold a JSON format | 7B or larger |
| The log says `AGENT_EXECUTOR asks for real execution, but no sandbox runtime is installed …` | `AGENT_EXECUTOR` is not `off` | Set `AGENT_EXECUTOR=off` |

```bash
docker compose -f compose/docker-compose.yml logs app | grep -iE 'assistant|llm|provider'
```
