#' @importFrom rlang %||%
#' @importFrom utils tail
NULL

#' Read bytes from the system CSPRNG
#'
#' @param n_bytes Number of bytes to read.
#' @return A raw vector of `n_bytes`, or `NULL` when unavailable.
#' @noRd
.zs_urandom_bytes <- function(n_bytes) {
  if (!file.exists("/dev/urandom")) {
    return(NULL)
  }

  tryCatch(
    {
      # `raw = TRUE` is required: /dev/urandom is a character device, and
      # without it file() signals "'raw = FALSE' but ... is not a regular
      # file", which would divert every token to the weak fallback below.
      con <- file("/dev/urandom", "rb", raw = TRUE)
      on.exit(close(con), add = TRUE)
      bytes <- readBin(con, "raw", n = n_bytes)
      if (length(bytes) == n_bytes) bytes else NULL
    },
    error = function(e) NULL
  )
}

#' Generate an unguessable token
#'
#' Returns 16 random bytes as 32 lowercase hexadecimal characters.
#'
#' @note The `rlang::hash(runif(1))` idiom previously used for the IPC token is
#'   seeded by R's RNG and is therefore reproducible after `set.seed()`. Use
#'   this helper for anything that must be unguessable by a third party.
#' @param n_bytes Number of random bytes behind the token.
#' @return A length-1 character vector of `2 * n_bytes` hexadecimal characters.
#' @noRd
.zs_random_token <- function(n_bytes = 16L) {
  # Portable and dependency-free on macOS, Linux and other unices.
  bytes <- .zs_urandom_bytes(n_bytes)

  # Windows, or any system without /dev/urandom. `openssl` is a hard
  # dependency precisely so that this path always exists: there is no weak
  # fallback, because a guessable token is worse than a clear failure.
  if (length(bytes) != n_bytes) {
    bytes <- tryCatch(
      openssl::rand_bytes(n_bytes),
      error = function(e) NULL
    )
  }

  if (length(bytes) != n_bytes) {
    stop(
      "Could not read ",
      n_bytes,
      " bytes from a cryptographic random source: neither '/dev/urandom' nor ",
      "openssl::rand_bytes() is usable in this session. zeroserve refuses to ",
      "serve data behind a guessable token.",
      call. = FALSE
    )
  }

  # Deliberately avoids runif(): a token must not depend on the R seed.
  paste(as.character(bytes), collapse = "")
}

#' Read and check the `zeroserve.base_url` option
#' @return The URL without a trailing slash, or `NULL` if the option is unset.
#' @noRd
.zs_base_url <- function() {
  base_url <- getOption("zeroserve.base_url")
  if (is.null(base_url) || identical(is.na(base_url), TRUE)) {
    return(NULL)
  }
  if (is.character(base_url) && length(base_url) == 1L) {
    base_url <- trimws(base_url)
    if (!nzchar(base_url)) {
      return(NULL)
    }
    if (grepl("^https?://[^/?#[:space:]]+[^?#[:space:]]*$", base_url)) {
      return(sub("/+$", "", base_url))
    }
  }
  stop(
    "The option `zeroserve.base_url` must be one http:// or https:// address ",
    "without a query (?) or fragment (#), for example ",
    "\"https://example.org/zeroserve\".",
    call. = FALSE
  )
}

#' Build the browser-facing URL for a registered resource
#'
#' `127.0.0.1` is only reachable by the browser when R runs on the same machine.
#' On RStudio Server, Posit Workbench, Connect, containers or over SSH the
#' address must be rewritten, either explicitly through the
#' `zeroserve.base_url` option or by the RStudio proxy helper.
#'
#' @param port Integer port the background server listens on.
#' @param token The resource's data-plane capability token.
#' @param path The registered resource path, e.g. `"/stream.arrow"`.
#' @return A length-1 character vector with the full URL.
#' @noRd
.zs_public_url <- function(port, token, path) {
  base_url <- .zs_base_url()
  if (!is.null(base_url)) {
    return(paste0(base_url, "/", token, path))
  }

  local_url <- sprintf("http://127.0.0.1:%s/%s%s", port, token, path)

  # Posit Workbench and RStudio Server proxy localhost ports as /p/<hash>/;
  # the whole URL has to be translated, not just the authority.
  if (
    requireNamespace("rstudioapi", quietly = TRUE) &&
      isTRUE(tryCatch(rstudioapi::isAvailable(), error = function(e) FALSE))
  ) {
    translated <- tryCatch(
      rstudioapi::translateLocalUrl(local_url, absolute = TRUE),
      error = function(e) NULL
    )
    if (
      is.character(translated) &&
        length(translated) == 1L &&
        !is.na(translated) &&
        grepl("^https?://", translated) &&
        !identical(translated, local_url)
    ) {
      return(translated)
    }

    # Fine in RStudio Desktop, but not when the browser is elsewhere
    mode <- tryCatch(rstudioapi::versionInfo()$mode, error = function(e) NULL)
    if (identical(mode, "server")) {
      warning(
        "RStudio Server did not translate the URL, so a browser on another ",
        "computer cannot open it. Set the option `zeroserve.base_url`, see ",
        "?`zeroserve-options`.",
        call. = FALSE
      )
    }
  }

  local_url
}

#' Build the request handler of the background server
#'
#' The background process runs exactly this function, and the tests call the
#' handler directly. It is sent to that process without its namespace, so it
#' must not use other internal functions of this package.
#'
#' @param ipc_token Secret for the control plane.
#' @param log_file Path of the log file.
#' @param max_chunk Largest number of bytes read into memory for one request.
#' @return An `httpuv` app: a list with the function `call(req)`.
#' @noRd
.zs_make_app <- function(ipc_token, log_file, max_chunk) {
  # Shared state for the registry
  registry <- new.env(parent = emptyenv())

  # Every data-plane rejection is this exact response: status 404, no
  # headers at all, body "Not Found". A probe without a token therefore
  # cannot tell which resources exist, and cannot read the rejection
  # cross-origin either.
  not_found <- list(
    status = 404L,
    headers = list(),
    body = "Not Found"
  )

  # Backing files that have gone missing, so that the log line below
  # is written once per file rather than once per request: a saved
  # widget retrying a fetch would otherwise grow the log without
  # bound on the single-threaded event loop.
  missing_logged <- new.env(parent = emptyenv())

  # The bytes of a path in the form used for comparing. A reverse proxy may
  # decode "%27" to "'" and merge "//" into "/" before it passes a request on,
  # so both are undone on both sides. Works on raw bytes, which never fails on
  # invalid text.
  comparable_path <- function(bytes) {
    hex_value <- function(code) {
      if (code >= 48L && code <= 57L) {
        code - 48L
      } else if (code >= 65L && code <= 70L) {
        code - 55L
      } else if (code >= 97L && code <= 102L) {
        code - 87L
      } else {
        NA_integer_
      }
    }
    codes <- as.integer(bytes)
    n <- length(codes)
    keep <- rep(TRUE, n)
    for (i in which(codes == 37L)) {
      # "%" of a pair that is already used up, or too close to the end
      if (!keep[i] || i + 2L > n) {
        next
      }
      value <- hex_value(codes[i + 1L]) * 16L + hex_value(codes[i + 2L])
      if (!is.na(value)) {
        codes[i] <- value
        keep[i + 1:2] <- FALSE
      }
    }
    codes <- codes[keep]
    slash <- codes == 47L
    codes[!(slash & c(FALSE, slash[-length(slash)]))]
  }

  # Resolve a data-plane path to its resource, or NULL.
  #
  # Served URLs are "/<32 hex>/<registered path>", where the first
  # segment is that resource's own capability token. A malformed
  # segment, an unknown path and a token belonging to a different
  # resource are all indistinguishable from each other: they return
  # NULL, never an error and never a different status, so the endpoint
  # is not an oracle for token or resource existence.
  resolve_resource <- function(path) {
    # Sliced on raw bytes because httpuv does not decode PATH_INFO, so
    # an invalid UTF-8 path would make substr() throw and turn the
    # uniform 404 into a 500. The hex segment is validated by byte
    # code for the same reason: a regexp on an invalid multibyte
    # string signals an error.
    bytes <- charToRaw(path)

    # "/" + 32 hex + "/", where that last "/" already begins the
    # registered path: a path of exactly "/" is 34 bytes and must stay
    # reachable, so the guard is 34 and not 35.
    if (length(bytes) < 34L) {
      return(NULL)
    }
    codes <- as.integer(bytes)
    if (codes[1L] != 47L || codes[34L] != 47L) {
      return(NULL)
    }
    hex <- codes[2:33]
    if (
      !all((hex >= 48L & hex <= 57L) | (hex >= 97L & hex <= 102L))
    ) {
      return(NULL)
    }

    candidate <- rawToChar(bytes[2:33])

    # Every record has its own token, so at most one matches. The path is
    # looked at only after that, so a request without a token learns nothing.
    for (key in ls(registry, all.names = TRUE)) {
      resource <- registry[[key]]
      stored <- resource$token
      if (
        length(stored) == 1L &&
          identical(as.character(stored)[[1L]], candidate)
      ) {
        # Keeps the leading "/" of the registered path.
        requested <- comparable_path(bytes[-seq_len(33L)])
        if (identical(requested, comparable_path(charToRaw(key)))) {
          return(resource)
        }
      }
    }
    NULL
  }

  # Headers of every response that carries data. "no-store" keeps browsers and
  # proxies from answering with a saved copy after the URL has been revoked.
  data_headers <- list(
    "Access-Control-Allow-Origin" = "*",
    "Access-Control-Allow-Methods" = "GET, HEAD, OPTIONS",
    "Access-Control-Allow-Headers" = "Range",
    "Access-Control-Expose-Headers" = "Content-Length, Content-Range",
    "Content-Encoding" = "identity",
    "Referrer-Policy" = "no-referrer",
    "Cache-Control" = "no-store"
  )

  # Plain digits: sprintf("%s", 100000) would give "1e+05"
  bytes_string <- function(n) sprintf("%.0f", n)

  # Serve a file, or the part of it named by a Range header
  serve_file <- function(path, method, range_header) {
    file_size <- file.info(path)$size
    file_headers <- c(data_headers, list("Accept-Ranges" = "bytes"))
    content_type <- list("Content-Type" = "application/octet-stream")

    if (is.null(range_header) || range_header == "") {
      headers <- c(
        content_type,
        list("Content-Length" = bytes_string(file_size)),
        file_headers
      )
      if (method == "HEAD") {
        return(list(
          status = 200L,
          headers = c(headers, list("Connection" = "close")),
          body = raw(0)
        ))
      }
      return(list(status = 200L, headers = headers, body = list(file = path)))
    }

    not_satisfiable <- function(message = "Range Not Satisfiable") {
      list(
        status = 416L,
        headers = c(
          file_headers,
          list("Content-Range" = paste0("bytes */", bytes_string(file_size)))
        ),
        body = message
      )
    }

    range_val <- gsub("\\s+", "", range_header)
    if (grepl(",", range_val)) {
      return(not_satisfiable("Multipart ranges not supported"))
    }
    matches <- regmatches(
      range_val,
      regexec("^bytes=(\\d*)-(\\d*)$", range_val)
    )[[1]]
    if (length(matches) < 3 || (matches[2] == "" && matches[3] == "")) {
      return(not_satisfiable())
    }

    if (matches[2] == "") {
      # "-N": the last N bytes
      start <- max(0, file_size - as.numeric(matches[3]))
      end <- file_size - 1
    } else {
      start <- as.numeric(matches[2])
      end <- if (matches[3] == "") file_size - 1 else as.numeric(matches[3])
      if (start > end) {
        return(not_satisfiable())
      }
      # A range may ask for more than there is and then gets what is left
      end <- min(end, file_size - 1)
    }
    if (start >= file_size) {
      return(not_satisfiable())
    }

    # Limit how much is read into memory at once. HEAD reads nothing and keeps
    # the full length, because DuckDB-Wasm takes the file size from it.
    if (method != "HEAD") {
      end <- min(end, start + max_chunk - 1)
    }
    headers <- c(
      content_type,
      list(
        "Content-Range" = sprintf(
          "bytes %s-%s/%s",
          bytes_string(start),
          bytes_string(end),
          bytes_string(file_size)
        ),
        "Content-Length" = bytes_string(end - start + 1)
      ),
      file_headers
    )
    if (method == "HEAD") {
      return(list(
        status = 206L,
        headers = c(headers, list("Connection" = "close")),
        body = raw(0)
      ))
    }

    con <- file(path, "rb")
    on.exit(close(con))
    seek(con, start)
    list(
      status = 206L,
      headers = headers,
      body = readBin(con, "raw", end - start + 1)
    )
  }

  # The answer to HEAD has the headers of the answer to GET, but never a body:
  # clients that keep the connection open would read it as the next answer.
  without_body <- function(response) {
    if (is.null(response$headers[["Content-Length"]])) {
      size <- if (is.raw(response$body)) {
        length(response$body)
      } else {
        nchar(response$body, type = "bytes")
      }
      response$headers[["Content-Length"]] <- bytes_string(size)
    }
    response$headers[["Connection"]] <- "close"
    response$body <- raw(0)
    response
  }

  # Write a line to the log once per missing file or memory region
  log_missing <- function(what, name) {
    if (!exists(name, envir = missing_logged)) {
      assign(name, TRUE, envir = missing_logged)
      write(
        sprintf("[%s] %s gone: %s", Sys.time(), what, name),
        log_file,
        append = TRUE
      )
    }
  }

  handle <- function(req) {
    path <- req$PATH_INFO
    method <- req$REQUEST_METHOD

    # 1. CORS Preflight (OPTIONS)
    #
    # Gated on the capability token: answering 204 for any path made
    # the instance fingerprintable cross-origin, which is exactly
    # what the token exists to prevent. A real client always
    # preflights the tokenised URL it was handed, and a browser
    # never calls the control plane.
    if (method == "OPTIONS") {
      if (is.null(resolve_resource(path))) {
        return(not_found)
      }
      return(list(
        status = 204L,
        headers = list(
          "Access-Control-Allow-Origin" = "*",
          "Access-Control-Allow-Methods" = "GET, HEAD, OPTIONS",
          "Access-Control-Allow-Headers" = "Range",
          "Access-Control-Max-Age" = "86400",
          "Referrer-Policy" = "no-referrer",
          "Content-Length" = "0",
          "Connection" = "close"
        ),
        body = raw(0)
      ))
    }

    # 2. Control Plane (/__zs__/)
    if (startsWith(path, "/__zs__/")) {
      # An unauthenticated probe gets the same uniform 404 as any
      # unknown path, not a 403: a distinct status at a fixed,
      # guessable path identified a zeroserve instance on the first
      # request and undid what gating the preflight bought. With a
      # valid token an unknown control endpoint already answers this
      # exact 404, so the two cases are indistinguishable.
      #
      # identical() rather than !=, and guarded on type and length,
      # so a hostile header value can only miss. A comparison that
      # signalled would escape the data branch's tryCatch and turn
      # into a 500, which would be an oracle all over again.
      token <- req$HTTP_X_ZEROSERVE_TOKEN
      if (
        !is.character(token) ||
          length(token) != 1L ||
          !identical(token, ipc_token)
      ) {
        return(not_found)
      }

      ctrl_path <- sub("^/__zs__", "", path)

      if (ctrl_path != "/ping") {
        write(
          sprintf(
            "[%s] Control Request: %s %s",
            Sys.time(),
            method,
            ctrl_path
          ),
          log_file,
          append = TRUE
        )
      }

      if (method == "POST" && ctrl_path == "/register") {
        tryCatch(
          {
            body_raw <- req$rook.input$read()
            resource_info <- jsonlite::fromJSON(
              rawToChar(body_raw),
              simplifyVector = FALSE
            )
            # Serving a layer again revokes all its earlier URLs, also those
            # under another path: "x.csv" replaces "x.txt".
            layer_id <- resource_info$resource$layer_id
            if (!is.null(layer_id)) {
              for (key in ls(registry, all.names = TRUE)) {
                if (identical(registry[[key]]$layer_id, layer_id)) {
                  rm(list = key, envir = registry)
                }
              }
            }
            registry[[resource_info$path]] <- resource_info$resource
            list(
              status = 200L,
              headers = list("Content-Type" = "application/json"),
              body = "{\"status\": \"ok\"}"
            )
          },
          error = function(e) {
            list(
              status = 500L,
              headers = list("Content-Type" = "text/plain"),
              body = as.character(e)
            )
          }
        )
      } else if (ctrl_path == "/ping") {
        list(
          status = 200L,
          headers = list("Content-Type" = "application/json"),
          body = "{\"status\": \"alive\"}"
        )
      } else if (ctrl_path == "/list") {
        # Strip the capability tokens: /list output ends up in bug
        # reports, and the registry keys are what callers need.
        reg_list <- lapply(as.list(registry), function(r) {
          r$token <- NULL
          r
        })
        list(
          status = 200L,
          headers = list("Content-Type" = "application/json"),
          body = jsonlite::toJSON(reg_list, auto_unbox = TRUE)
        )
      } else if (ctrl_path == "/clear") {
        rm(list = names(registry), envir = registry)
        list(
          status = 200L,
          headers = list("Content-Type" = "application/json"),
          body = "{\"status\": \"cleared\"}"
        )
      } else {
        list(status = 404L, headers = list(), body = "Not Found")
      }
    } else {
      # 3. Data Plane
      resource <- resolve_resource(path)
      if (is.null(resource)) {
        return(not_found)
      }

      tryCatch(
        {
          # identical() rather than ==: a record with a missing or
          # malformed `type` must fall through to the uniform 404,
          # not raise "argument is of length zero" and answer 500.
          if (identical(resource$type, "file")) {
            if (!file.exists(resource$path)) {
              # Kept off the wire, on purpose: the response has to be
              # byte-identical to every other rejection. The log is
              # where this case is debuggable.
              # Never log `path`: it carries the capability token,
              # and logs get pasted into bug reports.
              log_missing("Backing file", resource$path)
              return(not_found)
            }
            return(serve_file(resource$path, method, req$HTTP_RANGE))
          } else if (identical(resource$type, "mori")) {
            # Fails, or gives NULL, when the shared memory is gone because R
            # freed it or has quit. mori has no separate class for this.
            mapped_buf <- tryCatch(
              mori::map_shared(resource$shm_name),
              error = function(e) NULL
            )
            if (is.null(mapped_buf)) {
              log_missing("Shared memory", resource$shm_name)
              return(not_found)
            }
            return(list(
              status = 200L,
              headers = c(
                list("Content-Type" = "application/vnd.apache.arrow.stream"),
                data_headers
              ),
              body = mapped_buf
            ))
          }
          not_found
        },
        error = function(e) {
          write(
            sprintf(
              "[%s] Data Request Error: %s",
              Sys.time(),
              e$message
            ),
            log_file,
            append = TRUE
          )
          list(
            status = 500L,
            headers = list("Access-Control-Allow-Origin" = "*"),
            body = "Internal Server Error"
          )
        }
      )
    }
  }

  list(
    call = function(req) {
      response <- handle(req)
      if (identical(req$REQUEST_METHOD, "HEAD")) {
        response <- without_body(response)
      }
      response
    }
  )
}

#' Start the background server for zeroserve
#'
#' @return Logical; TRUE if server is running.
#' @noRd
start_server <- function() {
  if (zs_server_status()) {
    return(TRUE)
  }
  # After a crash: what the dead server served cannot be reached any more.
  # Files stay until an explicit stop or clear, as one may be served again now.
  .zeroserve_env$mori_buffers <- list()

  # NULL: the background process picks a free port. Not done here, because
  # httpuv hangs in a forked copy of R, as made by parallel::mclapply().
  port <- getOption("zeroserve.port")

  # The control-plane token never reaches a browser. Data-plane capability
  # tokens are minted per resource in register_resource().
  ipc_token <- .zs_random_token() # Shared secret for control plane
  max_chunk <- getOption("zeroserve.max_chunk", 104857600L) # Default 100MB

  log_file <- tempfile("zeroserve_server_", fileext = ".log")

  # The secret goes through a private file, not through the arguments: callr
  # records those when OpenTelemetry tracing is on.
  token_file <- tempfile("zeroserve_token_")
  file.create(token_file)
  Sys.chmod(token_file, "600")
  writeLines(ipc_token, token_file)

  # Appears once our own process holds the port. Only then is the secret sent
  # there, so it never reaches another program listening on that port.
  ready_file <- tempfile("zeroserve_ready_")
  on.exit(
    unlink(c(token_file, ready_file, paste0(ready_file, "_new"))),
    add = TRUE
  )

  make_app <- .zs_make_app
  environment(make_app) <- globalenv()

  server <- callr::r_bg(
    func = function(
      port,
      token_file,
      ready_file,
      log_file,
      max_chunk,
      make_app,
      parent_pid
    ) {
      tryCatch(
        {
          ipc_token <- readLines(token_file, warn = FALSE)
          unlink(token_file)

          write(
            sprintf("[%s] Background Process Started", Sys.time()),
            log_file
          )

          app <- make_app(ipc_token, log_file, max_chunk)
          if (is.null(port)) {
            port <- tryCatch(
              httpuv::randomPort(min = 8000L, max = 9000L, n = 20),
              # Fails in some sandboxed environments
              error = function(e) 8000L + (as.integer(Sys.time()) %% 1000L)
            )
          }

          write(
            sprintf(
              "[%s] Starting HTTP server on port %s...",
              Sys.time(),
              port
            ),
            log_file,
            append = TRUE
          )
          httpuv::startServer("127.0.0.1", port, app = app)
          # Renamed when complete, so that it is never read half-written
          writeLines(as.character(port), paste0(ready_file, "_new"))
          file.rename(paste0(ready_file, "_new"), ready_file)

          # Do not go on serving data when R was killed or has crashed. On
          # Windows signal 0 would end the process instead of looking for it.
          parent_runs <- function() {
            .Platform$OS.type == "windows" || tools::pskill(parent_pid, 0L)
          }
          while (parent_runs()) {
            httpuv::service(1000)
          }
        },
        error = function(e) {
          write(
            sprintf("[%s] FATAL BACKGROUND ERROR: %s", Sys.time(), e$message),
            log_file,
            append = TRUE
          )
        }
      )
    },
    args = list(
      port = port,
      token_file = token_file,
      ready_file = ready_file,
      log_file = log_file,
      max_chunk = max_chunk,
      make_app = make_app,
      parent_pid = Sys.getpid()
    ),
    stderr = log_file,
    stdout = log_file
  )

  .zeroserve_env$server <- server
  .zeroserve_env$ipc_token <- ipc_token
  .zeroserve_env$log_file <- log_file
  .zeroserve_env$port <- port

  # Wait and verify
  success <- FALSE
  last_error <- "No error recorded"
  deadline <- Sys.time() + 15
  while (Sys.time() < deadline) {
    # Check if process is still alive first
    if (!server$is_alive()) {
      last_error <- "Background process died"
      break
    }

    if (file.exists(ready_file)) {
      .zeroserve_env$port <- as.integer(readLines(ready_file))
      res <- tryCatch(.send_ipc("/ping"), error = identity)
      if (inherits(res, "error")) {
        last_error <- conditionMessage(res)
      } else if (identical(res$status, "alive")) {
        success <- TRUE
        break
      }
    }
    Sys.sleep(0.1)
  }

  if (!success) {
    # Do not leave a half-started process behind. Files stay, so that serving
    # can be tried again, for example on another port.
    server$kill()
    .zs_forget_server()
    msg <- if (file.exists(log_file)) {
      tail(readLines(log_file, warn = FALSE), 20)
    } else {
      "No logs found."
    }
    stop(sprintf(
      "Failed to start background IPC server.\nLast IPC Error: %s\nBackground Logs:\n%s",
      last_error,
      paste(msg, collapse = "\n")
    ))
  }
  return(TRUE)
}

#' Leave the server of a parent process alone
#'
#' A forked copy of R, as made by `parallel::mclapply()`, inherits the records
#' of its parent's server, but must not stop it or delete what it serves. The
#' copy therefore starts with empty records. It keeps the inherited objects, so
#' that garbage collection in the copy cannot release them either.
#' @noRd
.zs_own_state <- function() {
  pid <- Sys.getpid()
  owner <- .zeroserve_env$owner_pid
  if (!is.null(owner) && owner != pid) {
    .zeroserve_env$inherited <- list(
      .zeroserve_env$inherited,
      .zeroserve_env$server,
      .zeroserve_env$mori_buffers
    )
    .zeroserve_env$server <- NULL
    .zeroserve_env$mori_buffers <- list()
    .zeroserve_env$temp_files <- character(0)
    .zeroserve_env$port <- NULL
    .zeroserve_env$ipc_token <- NULL
    .zeroserve_env$log_file <- NULL
  }
  .zeroserve_env$owner_pid <- pid
  invisible(NULL)
}

#' Forget the background server and everything it served
#' @noRd
.zs_reset_state <- function() {
  .zs_own_state()
  .zeroserve_env$mori_buffers <- list()
  if (length(.zeroserve_env$temp_files) > 0) {
    unlink(.zeroserve_env$temp_files, recursive = TRUE)
  }
  .zeroserve_env$temp_files <- character(0)
  .zs_forget_server()
}

#' Forget the background process only
#' @noRd
.zs_forget_server <- function() {
  .zeroserve_env$server <- NULL
  .zeroserve_env$port <- NULL
  .zeroserve_env$ipc_token <- NULL
  invisible(NULL)
}

#' Send a command to the background IPC server
#' @param stop_on_error Logical; if TRUE, stop() on error.
#' @noRd
.send_ipc <- function(endpoint, payload = NULL, stop_on_error = TRUE) {
  h <- curl::new_handle()

  # Set a short timeout for internal IPC and bypass proxies
  curl::handle_setopt(
    h,
    connecttimeout = 2,
    timeout = 5,
    noproxy = "127.0.0.1,localhost"
  )

  headers <- list("X-Zeroserve-Token" = .zeroserve_env$ipc_token)

  # Single port architecture - control endpoints live under /__zs__/
  url <- sprintf("http://127.0.0.1:%s/__zs__%s", .zeroserve_env$port, endpoint)

  if (!is.null(payload)) {
    curl::handle_setopt(
      h,
      post = TRUE,
      postfields = jsonlite::toJSON(payload, auto_unbox = TRUE)
    )
    headers["Content-Type"] <- "application/json"
  }

  do.call(curl::handle_setheaders, c(list(h), headers))

  result <- tryCatch(
    {
      res <- curl::curl_fetch_memory(url, handle = h)
      if (res$status_code >= 400) {
        msg <- sprintf(
          "IPC Request Failed (%s): %s",
          res$status_code,
          rawToChar(res$content)
        )
        if (stop_on_error) stop(msg) else return(NULL)
      }
      jsonlite::fromJSON(rawToChar(res$content))
    },
    error = function(e) {
      if (stop_on_error) stop(e) else NULL
    }
  )

  return(result)
}

#' Check if the zeroserve background server is running
#'
#' @param ping Logical; if TRUE, also send an IPC ping to verify the event loop.
#' @return Logical; TRUE if the server process is alive (and responsive if ping=TRUE).
#' @export
#'
#' @examples
#' zs_server_status()
zs_server_status <- function(ping = FALSE) {
  .zs_own_state()
  if (is.null(.zeroserve_env$server)) {
    return(FALSE)
  }

  if (inherits(.zeroserve_env$server, "process")) {
    alive <- .zeroserve_env$server$is_alive()
    if (!alive) {
      return(FALSE)
    }
    if (!ping) {
      return(TRUE)
    }

    res <- .send_ipc("/ping", stop_on_error = FALSE)
    return(!is.null(res) && identical(res$status, "alive"))
  }

  FALSE
}

#' Get the background server logs
#'
#' @param n Number of lines to return from the end of the log.
#' @return A character vector of log lines.
#' @export
#'
#' @examples
#' \dontrun{
#' zs_server_logs()
#' }
zs_server_logs <- function(n = 20) {
  log_file <- .zeroserve_env$log_file

  if (is.null(log_file) || !file.exists(log_file)) {
    message("No server logs found.")
    return(invisible(character(0)))
  }

  tail(readLines(log_file, warn = FALSE), n = n)
}

#' Stop the background zeroserve server
#'
#' @return Logical; TRUE if server was stopped, FALSE if it wasn't running.
#' @export
#'
#' @examples
#' \dontrun{
#' zs_stop_server()
#' }
zs_stop_server <- function() {
  was_running <- zs_server_status()
  if (was_running) {
    .zeroserve_env$server$kill()
  }

  # Also when the process has died by itself
  .zs_reset_state()

  was_running
}

#' Clear the zeroserve resource registry
#'
#' This stops serving all currently registered resources and frees
#' associated memory buffers, which revokes every URL handed out so far.
#'
#' @return Logical; `TRUE` if the registry was cleared. `FALSE`, with a
#'   warning, when the background server is running but could not be reached
#'   to clear it: the served URLs are then still live.
#' @export
#'
#' @examples
#' \dontrun{
#' zs_clear_registry()
#' }
zs_clear_registry <- function() {
  .zs_own_state()

  # Free shared memory buffers in the main process
  .zeroserve_env$mori_buffers <- list()

  # Clean up temp files
  if (length(.zeroserve_env$temp_files) > 0) {
    unlink(.zeroserve_env$temp_files, recursive = TRUE)
    .zeroserve_env$temp_files <- character(0)
  }

  # Tell the background server to clear its in-memory registry. This is the
  # documented way to revoke a URL, so a request that never landed -- the
  # event loop is single-threaded and .send_ipc() times out after 5s -- must
  # not be reported as a successful revocation.
  if (zs_server_status()) {
    cleared <- tryCatch(
      !is.null(.send_ipc("/clear")),
      error = function(e) FALSE
    )
    if (!isTRUE(cleared)) {
      warning(
        "Could not reach the background server to clear its registry: the ",
        "URLs served so far may still be live. Use zs_stop_server() to ",
        "revoke them unconditionally.",
        call. = FALSE
      )
      return(FALSE)
    }
  }

  return(TRUE)
}

#' Build the URL path for a layer
#'
#' Encodes everything that is not safe in a URL, such as spaces. Browsers
#' resolve "." and ".." before they send a request, which would remove parts of
#' the path, even the token. Such names are therefore refused.
#'
#' @param layer_id The layer identifier. "/" is kept as a separator.
#' @param ext File extension without the dot, or `""`.
#' @noRd
.zs_resource_path <- function(layer_id, ext = "") {
  if (!is.character(layer_id) || length(layer_id) != 1L || is.na(layer_id)) {
    stop("`layer_id` must be a single string.", call. = FALSE)
  }
  name <- if (ext == "") layer_id else paste0(layer_id, ".", ext)
  if (any(strsplit(name, "/", fixed = TRUE)[[1]] %in% c(".", ".."))) {
    stop("`layer_id` must not contain \".\" or \"..\" as a path part.", call. = FALSE)
  }
  encoded <- utils::URLencode(enc2utf8(name), reserved = TRUE, repeated = TRUE)
  paste0("/", gsub("%2F", "/", encoded, fixed = TRUE))
}

#' Register a resource with the background server
#'
#' A fresh capability token is minted for every registration and stored on the
#' resource record, so a leaked URL exposes that one resource rather than the
#' whole session. Registering the same path or the same `layer_id` again
#' replaces the older records, which is what revokes their URLs;
#' [zs_clear_registry()] drops the records outright.
#'
#' @param path The URL path (e.g., "/layer_1.arrow").
#' @param resource A list describing the resource (type, layer_id, and path or
#'   shm_name).
#' @return The full browser-facing URL, including the resource's token.
#' @noRd
register_resource <- function(path, resource) {
  if (startsWith(path, "/__zs__/")) {
    stop("Path prefix '/__zs__/' is reserved for internal control endpoints.")
  }
  .zs_base_url() # Stop on an unusable option before anything is served

  start_server()

  resource$token <- .zs_random_token()

  # Before registering, because that revokes the earlier URL of the layer: if
  # no URL can be made, the earlier one has to stay valid.
  url <- .zs_public_url(.zeroserve_env$port, resource$token, path)

  .send_ipc("/register", list(path = path, resource = resource))

  url
}
