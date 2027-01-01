# Check if the zeroserve background server is running

Check if the zeroserve background server is running

## Usage

``` r
zs_server_status(ping = FALSE)
```

## Arguments

- ping:

  Logical; if TRUE, also send an IPC ping to verify the event loop.

## Value

Logical; TRUE if the server process is alive (and responsive if
ping=TRUE).

## Examples

``` r
zs_server_status()
#> [1] FALSE
```
