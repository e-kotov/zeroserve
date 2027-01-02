# Clear the zeroserve resource registry

This stops serving all currently registered resources and frees
associated memory buffers, which revokes every URL handed out so far.

## Usage

``` r
zs_clear_registry()
```

## Value

Logical; `TRUE` if the registry was cleared. `FALSE`, with a warning,
when the background server is running but could not be reached to clear
it: the served URLs are then still live.

## Examples

``` r
if (FALSE) { # \dontrun{
zs_clear_registry()
} # }
```
