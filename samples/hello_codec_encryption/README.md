# `samples/hello_codec_encryption`

Canonical standalone Blood Temporal sample demonstrating end-to-end payload encryption with RFC 8439 ChaCha20-Poly1305 (`temporal.PayloadCodec.ChaCha20Poly1305`) and Blood's built-in HTTP Codec Server (`temporal.codec_server.CodecServer`):

- Worker and HTTP Codec Server share the same `ChaCha20KeyRing` (`--codec-port <port>`)
- Live harness passes `--codec-endpoint` on `workflow start` and `workflow result` while capturing raw history **without** decoding
- Asserts `binary/encrypted` + `encryption-key-id` wire metadata and absence of the plaintext sentinel in raw Temporal Server history
- Hermetic boundary tests in `workflow_tests.blood` verify wrong-key and tampered-ciphertext decryption failures

> **Note:** Sample key material is ephemeral and for local testing/demos only. Never hardcode encryption keys in production.

## Verify via harness

```sh
scripts/run-samples.sh --hermetic --sample hello_codec_encryption
scripts/run-samples.sh --live --sample hello_codec_encryption
```
