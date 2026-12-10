# PlaceOS Build Driver Service

[PlaceOS](https://place.technology/) service for compiling and storing PlaceOS drivers.

## Contributing

See [`CONTRIBUTING.md`](./CONTRIBUTING.md).


## Testing

`crystal spec`

* to run in development mode `crystal ./src/app.cr`

## Compiling

`crystal build ./src/app.cr`

### Deploying

Once compiled you are left with a binary `./app`

* for help `./app --help`
* viewing routes `./app --routes`
* run on a different port or host `./app -b 0.0.0.0 -p 80`

### Driver architectures

Every build produces drivers for both `amd64` and `arm64`, whichever the service is requested for.
Drivers for the host's architecture are compiled natively, and for the other cross-compiled, so a single build service can serve PlaceOS clusters of either architecture.
Driver metadata and defaults are read from the native build, they're the same for every architecture.

Cross-compiling links with `clang` and `lld` against a sysroot of the other platform's static libraries, built into the image by [`docker/cross-sysroot.sh`](./docker/cross-sysroot.sh).
The sysroot is looked up in `CROSS_SYSROOT_PATH` (default `/opt/sysroot`), if it's missing only the host's architecture is built.
