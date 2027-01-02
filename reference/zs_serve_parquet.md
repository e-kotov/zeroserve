# Serve data via Out-Of-Core Parquet export

Serve data via Out-Of-Core Parquet export

## Usage

``` r
zs_serve_parquet(
  data,
  query = NULL,
  engine = c("duckdb", "arrow"),
  layer_id = "stream",
  crs = NULL
)
```

## Arguments

- data:

  A DuckDB connection OR a spatial object (sf, data.frame, etc.).

- query:

  A SQL query string or table name (required if 'data' is a connection).

- engine:

  The engine to use for writing Parquet: "duckdb" or "arrow".

- layer_id:

  A unique identifier for this data stream. Serving the same `layer_id`
  again revokes its earlier URL.

- crs:

  Optional Coordinate Reference System.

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
url <- zs_serve_parquet(nc)
print(url)
zs_stop_server()
} # }
```
