#' Options used by zeroserve
#'
#' @description
#' `zeroserve` reads the following global options, which can be set with
#' [options()] or in an `.Rprofile`.
#'
#' @section Options:
#'
#' \describe{
#'   \item{`zeroserve.port`}{Integer port for the background server. When unset,
#'     a free port between 8000 and 9000 is chosen at server start.}
#'   \item{`zeroserve.max_chunk`}{Maximum number of bytes returned for a single
#'     HTTP Range request. Larger ranges are truncated to this size to bound
#'     server memory. Defaults to `104857600` (100 MB).}
#'   \item{`zeroserve.base_url`}{Public address of the background server, for
#'     browsers that are not on the same machine as R. The secret token and the
#'     path of the data are added to it. It must start with `http://` or
#'     `https://` and may have a path, but no query or fragment. Use `https`
#'     when the page that shows the data uses `https`, or the browser will
#'     block the request. The option only changes the URL. The server still listens on `127.0.0.1`
#'     only, so a proxy on the R machine has to pass requests on to it. Set
#'     `zeroserve.port` as well, so that the proxy knows the port. When unset,
#'     zeroserve returns `http://127.0.0.1:<port>/...`, translated through
#'     \pkg{rstudioapi} in RStudio Server and Posit Workbench.}
#' }
#'
#' @section Data-plane token:
#'
#' Every served URL contains an unguessable capability token as its first path
#' segment, for example `http://127.0.0.1:8080/6b1f.../stream.arrow`. The token
#' is minted **per resource**, so a URL that leaks -- baked into a saved widget,
#' a knitted document or a pasted issue comment -- exposes at most that one
#' resource, and never anything registered afterwards.
#'
#' A URL is revoked by [zs_clear_registry()], by [zs_stop_server()], or by
#' serving the same `layer_id` again: the re-serve mints a new token, and the
#' URL returned earlier for that layer stops working. Served data is marked
#' `Cache-Control: no-store`, but copies that were already downloaded cannot be
#' recalled. A served file is read anew for every request, so a URL always
#' shows the current content of the file.
#'
#' A request with a missing, malformed or mismatched token receives a 404 that
#' is byte-identical to the one for an unknown path and carries no CORS headers,
#' so the endpoint reveals neither which tokens nor which resources exist. The
#' `OPTIONS` preflight is gated the same way.
#'
#' Served responses carry `Referrer-Policy: no-referrer`, but only as defence
#' in depth: that header governs requests originating from a served response,
#' not from the page embedding it, so whether a tokenised URL leaks in a
#' `Referer` header remains the embedding page's decision. The token is a
#' secret in a URL. Always use the URL returned by the `zs_serve_*()` functions
#' rather than constructing one by hand, and do not publish it.
#'
#' @examples
#' # A proxy passes https://analysis.example.org/zeroserve/ on to port 8080:
#' \dontrun{
#' options(
#'   zeroserve.port = 8080,
#'   zeroserve.base_url = "https://analysis.example.org/zeroserve"
#' )
#' }
#'
#' @return No return value. This page describes options that are set with
#'   [options()].
#' @name zeroserve-options
NULL
