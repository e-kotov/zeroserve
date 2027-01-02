# Serve an existing file via HTTP with Range request support

Serve an existing file via HTTP with Range request support

## Usage

``` r
zs_serve_file(file_path, layer_id = "stream")
```

## Arguments

- file_path:

  Path to the file on disk.

- layer_id:

  A unique identifier for this data stream. Serving the same `layer_id`
  again revokes its earlier URL.

## Value

The URL to give to the browser, as one string. It contains a secret
token, so treat it like a password. See
[`?"zeroserve-options"`](https://e-kotov.github.io/zeroserve/reference/zeroserve-options.md)
for R sessions on another computer.

## Examples

``` r
if (FALSE) { # \dontrun{
temp_f <- tempfile(fileext = ".txt")
writeLines("hello world", temp_f)
url <- zs_serve_file(temp_f)
print(url)
zs_stop_server()
} # }
```
