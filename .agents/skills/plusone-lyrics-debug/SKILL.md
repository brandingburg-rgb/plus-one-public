---
name: plusone-lyrics-debug
description: Investigate LRCLIB lookup failures, lyrics parsing, caching and karaoke synchronization.
---

# plusone-lyrics-debug
Read TASK.md and docs/ACCEPTANCE.md L01–L07. Reproduce exact user lookup and compare actual API response metadata with search. Add regression fixture with synthetic lyrics, test ranking, cancellation, retry, parser fallback and empty/error states. Do not store full protected lyrics. Do not invent timestamps. Check clock/offset, seek and transitions. Record evidence and remaining limitations.
