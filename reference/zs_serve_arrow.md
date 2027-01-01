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

  A unique identifier for this data stream.

- crs:

  Optional Coordinate Reference System.

- chunk_size:

  Maximum rows per Arrow record batch for a `duckspatial_df`. Smaller
  batches let streaming browser consumers render data progressively.
  Defaults to 1,000,000 rows.

## Value

A URL string pointing to the localhost background server.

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
