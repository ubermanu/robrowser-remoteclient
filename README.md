# robrowser-remoteclient

Serves the assets of a Ragnarok Online client over HTTP, for use as a remote
client by [roBrowser](https://github.com/MrAntares/roBrowserLegacy).

Files are looked up in the loose directories (`data`, `BGM`, `System`, `AI`)
first, then in the GRF archives listed in `DATA.INI`, in priority order.
Lookups are case-insensitive and accept both `/` and `\` separators.

## Usage

```sh
robrowser-remoteclient /path/to/client
```

| Option        | Environment                     | Default        |
| ------------- | ------------------------------- | -------------- |
| `<client>`    | —                               | required       |
| `--bind ADDR` | `ROBROWSER_REMOTECLIENT_BIND`   | `0.0.0.0:8080` |
| `--cors`      | `ROBROWSER_REMOTECLIENT_CORS`   | off            |
| `--search`    | `ROBROWSER_REMOTECLIENT_SEARCH` | off            |

## Search

With `--search`, `POST /` answers file name searches. The body is
`filter=<regex>`, form-encoded, and the reply is the matched names, one per
line, separated by backslashes as the client spells them.

```sh
curl -X POST http://localhost:8080/ --data-urlencode 'filter=data\\[^\0]+'
```

> [!TIP]
> roBrowser needs this for the GRF, map, RSM and STR viewers.
> Leave it off otherwise, since a search walks every file table in full.
> A search that takes over 5 seconds gets a 503.

## Docker

```sh
docker run --rm -p 8080:8080 -v /path/to/client:/client:ro \
  ghcr.io/ubermanu/robrowser-remoteclient
```

Or as a Docker Compose service:

```yaml
services:
  remoteclient:
    image: ghcr.io/ubermanu/robrowser-remoteclient
    volumes:
      - ./client:/client:ro
    ports:
      - "8080:8080"
    environment:
      ROBROWSER_REMOTECLIENT_CORS: "true"
```

## Build

You need [Blood](https://github.com/anomalyco/blood) 0.0.23 and Clang 16 or later.

```sh
blood build -o robrowser-remoteclient
```

The binary targets recent CPUs (AVX2, or Armv8.2 on arm64). Set
`BLOOD_CPU=generic` to run it on older ones.

Run the tests with `blood test`.
