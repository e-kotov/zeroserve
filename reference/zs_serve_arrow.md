# Serve an object via In-Memory Arrow IPC (mori)

Serve an object via In-Memory Arrow IPC (mori)

## Usage

``` r
zs_serve_arrow(
  x,
  query = NULL,
  layer_id = "stream",
  crs = NULL,
  chunk_size = 1e+06
)
```

## Arguments

- x:

  A spatial object (e.g. `sf`, `duckspatial_df`), data frame,
  `nanoarrow_array_stream`, DuckDB connection, or DuckDB-backed lazy
  table.

- query:

  A SQL query string or simple table name. Required when `x` is a DuckDB
  connection.

- layer_id:

  A unique identifier for this data stream. Serving the same `layer_id`
  again revokes its earlier URL.

- crs:

  Optional Coordinate Reference System.

- chunk_size:

  Maximum rows per Arrow record batch for a `duckspatial_df`. Smaller
  batches let streaming browser consumers render data progressively.
  Defaults to 1,000,000 rows.

## Value

The URL to give to the browser, as one string. It contains a secret
token, so treat it like a password. See
[`?"zeroserve-options"`](https://e-kotov.github.io/zeroserve/reference/zeroserve-options.md)
for R sessions on another computer.

## Examples

``` r
if (FALSE) { # \dontrun{
library(sf)
nc <- st_read(system.file("shape/nc.shp", package = "sf"), quiet = TRUE)
url <- zs_serve_arrow(nc)
print(url)
zs_stop_server()
} # }
```
