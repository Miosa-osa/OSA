# Fireworks AI

> Optimized open model serving with fast inference

## Setup

```bash
FIREWORKS_API_KEY="fw_..."
```

Get a key at [fireworks.ai](https://fireworks.ai).

## Models

The model list is read from your account, not a frozen list baked into the
build. Fireworks serves a large, moving catalog — routers plus the base models
behind them — so OSA reads `/v1/models` with your key and offers what you are
actually entitled to.

`auto` is the default and the one id guaranteed to exist for any key. It is
Fireworks' Nexus Auto router: it decides per turn whether a Fireworks open model
or a closed Anthropic / OpenAI model answers. The response's `model` field names
whichever model actually served the turn, so `auto` never hides what answered.

Pinned ids work too, in the form `accounts/fireworks/models/<name>`. A model can
also be named that this build has never heard of — if your account is entitled to
it, it is selectable once the catalog has been read.

Discovery is cached, and the curated fallback below keeps the picker usable when
Fireworks cannot be reached. It is a fallback, not the offer — run `/model
fireworks` with your key to see the real one.

## Letting `auto` reach Claude and GPT

`auto` can only route to a closed model when that provider's credential arrives
with the request. OSA forwards these headers to Fireworks on `auto` requests
whenever the variables are set. Requests to a pinned model never carry them:

```bash
ANTHROPIC_API_KEY="sk-ant-..."   # sent as x-anthropic-api-key
OPENAI_API_KEY="sk-..."          # sent as x-openai-api-key
```

With neither set, `auto` stays on Fireworks' own open models. The alternative is
an account-level Fireworks Provider Key, which this codebase cannot provision —
use the variables above.

## One key, every model

This is the reason to use Fireworks as a provider rather than one more
OpenAI-compatible endpoint: a single `fw_...` key reaches every model on the
platform, open and closed, and adds Claude and GPT the moment you supply those
keys. Switching between a cheap open model and a frontier closed model is a
model id, not another account.

## Why Use Fireworks

- **One key, every model** — `auto` alone reaches open and closed models
- **Optimized inference** — custom serving stack for open models
- Good balance of speed and quality
- Competitive pricing
- Strong function calling support with FireFunction

## Switching

```
/model fireworks
```

Then pick `auto` or any model your account offers.

## Configuration

```elixir
config :optimal_system_agent, :fireworks,
  api_key: System.get_env("FIREWORKS_API_KEY"),
  model: "auto",
  url: "https://api.fireworks.ai/inference/v1"
```
