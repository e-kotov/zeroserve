# Introduction to zeroserve

`zeroserve` provides a high-performance transport layer for serving data
from R to web frontends. It is frontend-agnostic and supports various
data formats and sources.

## Core Concepts

The package focuses on two main methods of serving data:

1.  **Arrow IPC Streams:** Disk-free, copy-minimized transport for data
    that fits in R, Mori shared memory, and browser memory. The complete
    result is serialized before the URL is returned.
2.  **Parquet Files:** Best for larger-than-memory data or data already
    on disk, served via HTTP with support for range requests.

## Basic Usage

### Serving an Arrow Stream

To serve an `sf` object as an Arrow stream:

``` r

library(zeroserve)
library(sf)
```

    Linking to GEOS 3.14.1, GDAL 3.12.2, PROJ 9.7.1; sf_use_s2() is TRUE

``` r

# Create some sample data
nc <- st_read(system.file("shape/nc.shp", package = "sf"), quiet = TRUE)

# Serve the data
url <- zs_serve_arrow(nc)
print(url)
```

    [1] "http://127.0.0.1:8714/79660bd3ed145f9e88afbeea7afff929/stream.arrow"

``` r

# Verify the data (e.g., using curl)
# This simulates what a frontend would do
res <- curl::curl_fetch_memory(url)
cat("Fetched", length(res$content), "bytes of Arrow IPC data\n")
```

    Fetched 56728 bytes of Arrow IPC data

``` r

# Clean up when done
zs_stop_server()
```

    [1] TRUE

### Serving native DuckSpatial GeoArrow to MapGL

DuckSpatial stays lazy until
[`zs_serve_arrow()`](https://e-kotov.github.io/zeroserve/reference/zs_serve_arrow.md)
requests its native GeoArrow stream. ZeroServe then materializes the
complete Arrow IPC result in memory and exposes it over HTTP without
creating a temporary Arrow payload file.

``` r

library(duckspatial)
library(zeroserve)
library(mapgl)
library(deckglgeoarrow)

countries <- ddbs_open_dataset(
  system.file("spatial/countries.geojson", package = "duckspatial")
)

url <- zs_serve_arrow(countries, layer_id = "countries")

maplibre(projection = "mercator") |>
  addSource(id = "countries", url = url) |>
  addGeoArrowPolygonLayer(
    source = "countries",
    layer_id = "countries",
    geom_column_name = attr(countries, "sf_column"),
    tooltip = "NAME_ENGL"
  )
```

This URL route differs from `geoarrowWidget(data =)`, which writes an
attachment file. Map renderers expect longitude/latitude coordinates;
apply any needed transform lazily in DuckSpatial before calling
[`zs_serve_arrow()`](https://e-kotov.github.io/zeroserve/reference/zs_serve_arrow.md).
For results too large to fit comfortably in memory, filter or aggregate
first, or use disk-backed
[`zs_serve_parquet()`](https://e-kotov.github.io/zeroserve/reference/zs_serve_parquet.md)/[`zs_serve_file()`](https://e-kotov.github.io/zeroserve/reference/zs_serve_file.md)
when the frontend supports those formats.

### Serving a Parquet File

To serve a DuckDB table as a streamable Parquet file:

``` r

library(zeroserve)
library(DBI)

# Connect to DuckDB
con <- dbConnect(duckdb::duckdb())
```

    duckdb keeps downloaded extensions and secrets in a temporary directory:
    ℹ /tmp/RtmpG3tCeY/duckdb
    This is removed when the R session ends.
    • Extensions are re-downloaded each session.
    • Secrets are lost.
    ℹ Run duckdb(shared_home = TRUE) (or create ~/.duckdb) to keep them (suitable for most users).
    ℹ Run duckdb(shared_home = FALSE) to accept the temporary directory (and silence this message).
    ℹ See ?duckdb_storage for details and alternatives.

``` r

# Load built-in data into DuckDB
dbWriteTable(con, "mtcars", mtcars)

# Serve a query result
url <- zs_serve_parquet(con, "SELECT * FROM mtcars", layer_id = "cars")
print(url)
```

    [1] "http://127.0.0.1:8256/bf7f1110dbb33edba47e74f62ecf7c79/cars.parquet"

``` r

# Verify the data
# The arrow package can read directly from the URL
df <- arrow::read_parquet(url)
head(df)
```

    # A data frame: 6 × 11
        mpg   cyl  disp    hp  drat    wt  qsec    vs    am  gear  carb
    * <dbl> <dbl> <dbl> <dbl> <dbl> <dbl> <dbl> <dbl> <dbl> <dbl> <dbl>
    1  21       6   160   110  3.9   2.62  16.5     0     1     4     4
    2  21       6   160   110  3.9   2.88  17.0     0     1     4     4
    3  22.8     4   108    93  3.85  2.32  18.6     1     1     4     1
    4  21.4     6   258   110  3.08  3.22  19.4     1     0     3     1
    5  18.7     8   360   175  3.15  3.44  17.0     0     0     3     2
    6  18.1     6   225   105  2.76  3.46  20.2     1     0     3     1

``` r

# Clean up
zs_stop_server()
```

    [1] TRUE

``` r

dbDisconnect(con)
```

## Advanced: HTTP Range Requests

One of the key features of `zeroserve` is its robust support for HTTP
Range requests (RFC 7233). This allows client-side applications (like
those using [DuckDB-Wasm](https://duckdb.org/docs/api/wasm/overview)) to
fetch only the specific parts of a Parquet file they need.

The handler is hardened to handle various client styles, including those
that add extra whitespace or use suffix-byte ranges:

``` r

# Serve a file
temp_p <- tempfile(fileext = ".parquet")
arrow::write_parquet(mtcars, temp_p)
url <- zs_serve_file(temp_p)

# Fetch a range with non-standard whitespace (handled automatically)
h <- curl::new_handle()
curl::handle_setheaders(h, Range = " bytes = 0 - 99 ")
res <- curl::curl_fetch_memory(url, handle = h)

# Parse and check headers
headers <- curl::parse_headers(res$headers)
print(res$status_code) # 206 (Partial Content)
```

    [1] 206

``` r

print(grep("Content-Range", headers, value = TRUE, ignore.case = TRUE))
```

    [1] "Content-Range: bytes 0-99/5211"
    [2] "Access-Control-Expose-Headers: Content-Length, Content-Range"

``` r

# Fetch only the last 500 bytes (suffix range)
curl::handle_setheaders(h, Range = "bytes=-500")
res_suffix <- curl::curl_fetch_memory(url, handle = h)
cat("Fetched last", length(res_suffix$content), "bytes\n")
```

    Fetched last 500 bytes

## Monitoring and Maintenance

### Server Status

You can check if the server is running using
[`zs_server_status()`](https://e-kotov.github.io/zeroserve/reference/zs_server_status.md).
For a more thorough check, use `ping = TRUE` to verify that the
background event loop is actually responsive:

``` r

# Basic process check
zs_server_status()
```

    [1] TRUE

``` r

# Deep health check (via IPC ping)
zs_server_status(ping = TRUE)
```

    [1] TRUE

### Logging

If you encounter issues, you can inspect the last few lines of the
background server log:

``` r

zs_server_logs(n = 10)
```

    [1] "[2027-01-02 09:28:23.765685] Background Process Started"
    [2] "[2027-01-02 09:28:23.949653] Starting HTTP server on port 8994..."
    [3] "[2027-01-02 09:28:24.022883] Control Request: POST /register"     

## Web Compatibility (CORS)

`zeroserve` is designed to work seamlessly with modern web browsers. It
includes built-in support for **CORS (Cross-Origin Resource Sharing)**,
including `OPTIONS` preflight requests. This means you can point tools
like [Deck.gl](https://deck.gl/) or
[geoarrow-js](https://github.com/geoarrow/geoarrow-js) directly at the
`zeroserve` URL without needing an intermediate proxy.

CORS is scoped to the URL you were actually given. Every served URL
carries a per-resource capability token as its first path segment, and
both the `GET` and the `OPTIONS` preflight succeed only for a URL that
resolves to a registered resource: the preflight of a token-less or
unknown URL is refused with the same opaque 404 as the request itself,
carrying no `Access-Control-*` headers at all. So pass the URL returned
by `zs_serve_*()` to the browser verbatim rather than rebuilding it by
hand. Served responses also carry `Referrer-Policy: no-referrer`, though
only as defence in depth: that header governs requests originating from
a served response, not from the page embedding it, so whether the token
leaks in a `Referer` header is still the embedding page’s decision. The
token is a secret in a URL – do not publish it.

## Next Steps

For more information, please refer to the function documentation.

``` r

# Clean up
zs_stop_server()
```

    [1] TRUE

``` r

zs_server_status()
```

    [1] FALSE

## Next Steps

For more information, please refer to the function documentation.
