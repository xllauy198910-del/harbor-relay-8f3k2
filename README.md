# Harbor

Small container service. Build with the included `Dockerfile`
(upstream binaries are downloaded and checksum-verified at build time).

## Configuration

Set these environment variables on the hosting platform:

| Variable     | Required | Description                                  |
|--------------|----------|----------------------------------------------|
| `APP_UUID`   | yes      | Client UUID                                  |
| `FEED_TOKEN` | yes      | Token for the subscription feed path         |
| `APP_DOMAIN` | no       | Public hostname (auto-detected on Render)    |

The container listens on `$PORT` (default 8080). No secrets are stored in
this repository.
