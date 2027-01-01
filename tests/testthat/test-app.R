# These tests call the request handler that the background server runs, without
# a second process. test-serve.R checks the same rules over HTTP.

secret <- strrep("5e", 16)
token <- strrep("ab", 16) # has letters, so that changing the case changes it
not_found <- list(status = 404L, headers = list(), body = "Not Found")
# The same answer to HEAD, which must not have a body
not_found_head <- list(
  status = 404L,
  headers = list("Content-Length" = "9", "Connection" = "close"),
  body = raw(0)
)

new_app <- function(max_chunk = 1000, log_file = tempfile()) {
  app <- zeroserve:::.zs_make_app(secret, log_file, max_chunk)
  request <- function(path, method = "GET", range = NULL, ipc = NULL, body = "") {
    app$call(list(
      PATH_INFO = path,
      REQUEST_METHOD = method,
      HTTP_RANGE = range,
      HTTP_X_ZEROSERVE_TOKEN = ipc,
      rook.input = list(read = function() charToRaw(body))
    ))
  }
  register <- function(path, resource, ipc = secret) {
    request(
      "/__zs__/register", "POST",
      ipc = ipc,
      body = as.character(jsonlite::toJSON(
        list(path = path, resource = resource),
        auto_unbox = TRUE
      ))
    )
  }
  list(
    request = request,
    register = register,
    data = function(path, ..., token_used = token) {
      request(paste0("/", token_used, path), ...)
    },
    log = function() paste(readLines(log_file, warn = FALSE), collapse = "\n")
  )
}

file_with <- function(text, ext = ".txt") {
  path <- tempfile(fileext = ext)
  writeBin(charToRaw(text), path)
  path
}

app_with_file <- function(text = "0123456789", ...) {
  app <- new_app(...)
  app$register("/x.txt", list(
    type = "file", layer_id = "x", path = file_with(text), token = token
  ))
  app
}

log_count <- function(app, text) {
  lengths(regmatches(app$log(), gregexpr(text, app$log(), fixed = TRUE)))
}

test_that("data needs exactly the right token", {
  app <- app_with_file()
  expect_equal(app$data("/x.txt")$status, 200L)

  wrong <- c(
    "/x.txt",
    "/",
    "",
    paste0("/", token),
    paste0("/", token, "/"),
    paste0("/", token, "/other.txt"),
    paste0("/", toupper(token), "/x.txt"),
    paste0("/", substr(token, 1, 31), "/x.txt"),
    paste0("/", token, "a/x.txt"),
    paste0("/", strrep("0", 32), "/x.txt"),
    paste0("/", secret, "/x.txt"),
    paste0("//", token, "/x.txt"),
    paste0("/", token, "/x.txt/"),
    paste0("/", token, "/x%2Etxt%00"),
    paste0("/", token, "/x.txt%"),
    paste0("/", token, "/x.txt%2"),
    paste0("/", token, "/x%252Etxt")
  )
  for (path in wrong) {
    for (method in c("GET", "HEAD", "POST", "OPTIONS")) {
      expect_identical(
        app$request(path, method),
        if (method == "HEAD") not_found_head else not_found,
        info = paste(method, path)
      )
    }
  }
})

test_that("a path that a proxy has rewritten still finds its resource", {
  app <- new_app()
  path <- zeroserve:::.zs_resource_path("a//it's r:o/w@x%41+M\u00fcnchen", "txt")
  app$register(path, list(
    type = "file", layer_id = "x", path = file_with("ok"), token = token
  ))
  rewritten <- c(
    path,
    # What nginx passes on: decoded, merged, and only partly encoded again
    "/a/it's%20r:o/w@x%2541+M%C3%BCnchen.txt",
    "/a/it's r:o/w@x%2541+M\u00fcnchen.txt"
  )
  for (p in rewritten) {
    expect_equal(app$data(p)$status, 200L, info = p)
  }
  # Lower case hexadecimal digits mean the same
  expect_equal(app$data(gsub("%3A", "%3a", path))$status, 200L)
  # "%2541" stands for the text "%41", which is not "A"
  expect_identical(app$data(sub("%2541", "A", path)), not_found)
  expect_identical(app$data(path, token_used = strrep("0", 32)), not_found)
})

test_that("layers whose names differ only by a slash stay apart", {
  app <- new_app()
  one <- strrep("11", 16)
  two <- strrep("22", 16)
  app$register("/a/b.txt", list(
    type = "file", layer_id = "a/b", path = file_with("one"), token = one
  ))
  app$register("/a//b.txt", list(
    type = "file", layer_id = "a//b", path = file_with("two"), token = two
  ))
  served <- function(token) {
    readLines(app$data("/a/b.txt", token_used = token)$body$file, warn = FALSE)
  }
  expect_equal(served(one), "one")
  expect_equal(served(two), "two")
})

test_that("no answer to HEAD has a body, and its length is that of GET", {
  app <- app_with_file()
  shared <- mori::share(charToRaw("arrow bytes"))
  app$register("/a.arrow", list(
    type = "mori", layer_id = "a", shm_name = mori::shared_name(shared), token = token
  ))
  app$register("/bad", list(type = "file", layer_id = "bad", path = 5, token = token))
  for (case in list(
    list("/x.txt", NULL, 200L, "10"),
    list("/a.arrow", NULL, 200L, "11"),
    list("/x.txt", "bytes=10-", 416L, "21"),
    list("/x.txt", "bytes=0-1,3-4", 416L, "30"),
    list("/unknown", NULL, 404L, "9"),
    list("/bad", NULL, 500L, "21")
  )) {
    res <- app$data(case[[1]], "HEAD", range = case[[2]])
    expect_identical(res$body, raw(0), info = case[[1]])
    expect_equal(res$status, case[[3]], info = case[[1]])
    expect_equal(res$headers[["Content-Length"]], case[[4]], info = case[[1]])
  }
})

test_that("a path with invalid UTF-8 is an ordinary 404", {
  app <- app_with_file()
  bad <- rawToChar(as.raw(c(charToRaw(paste0("/", token, "/")), 0xff, 0xfe)))
  expect_identical(app$request(bad), not_found)
})

test_that("the control plane needs the secret, above all for changes", {
  app <- app_with_file()
  other <- list(type = "file", layer_id = "y", path = file_with("other"), token = token)
  for (ipc in list(NULL, "", token, strrep("0", 32), c(secret, secret), 1)) {
    expect_identical(app$register("/y.txt", other, ipc = ipc), not_found)
    for (endpoint in c("ping", "list", "clear", "unknown")) {
      expect_identical(
        app$request(paste0("/__zs__/", endpoint), ipc = ipc),
        not_found
      )
    }
  }
  # Nothing was registered or cleared
  expect_identical(app$data("/y.txt"), not_found)
  expect_equal(app$data("/x.txt")$status, 200L)
})

test_that("control endpoints work with the secret", {
  app <- app_with_file()
  expect_match(app$request("/__zs__/ping", ipc = secret)$body, "alive")

  listed <- as.character(app$request("/__zs__/list", ipc = secret)$body)
  expect_match(listed, "/x.txt", fixed = TRUE)
  expect_false(grepl(token, listed, fixed = TRUE))

  expect_identical(app$request("/__zs__/unknown", ipc = secret), not_found)
  expect_identical(app$request("/__zs__/register", "GET", ipc = secret), not_found)
  broken <- app$request("/__zs__/register", "POST", ipc = secret, body = "{not json")
  expect_equal(broken$status, 500L)

  expect_match(app$request("/__zs__/clear", ipc = secret)$body, "cleared")
  expect_identical(app$data("/x.txt"), not_found)
})

test_that("serving a layer again revokes its earlier URLs only", {
  app <- app_with_file("old")
  app$register("/other.txt", list(
    type = "file", layer_id = "other", path = file_with("other"), token = token
  ))
  new_token <- strrep("cd", 16)
  app$register("/x.csv", list(
    type = "file", layer_id = "x", path = file_with("new"), token = new_token
  ))
  expect_identical(app$data("/x.txt"), not_found)
  expect_equal(app$data("/x.csv", token_used = new_token)$status, 200L)
  expect_equal(app$data("/other.txt")$status, 200L)
})

test_that("the preflight of a valid URL allows Range requests from any page", {
  res <- app_with_file()$data("/x.txt", "OPTIONS")
  expect_equal(res$status, 204L)
  expect_equal(res$headers[["Access-Control-Allow-Origin"]], "*")
  expect_equal(res$headers[["Access-Control-Allow-Methods"]], "GET, HEAD, OPTIONS")
  expect_equal(res$headers[["Access-Control-Allow-Headers"]], "Range")
})

test_that("every response with data has the same protective headers", {
  app <- app_with_file()
  shared <- mori::share(charToRaw("arrow bytes"))
  app$register("/a.arrow", list(
    type = "mori", layer_id = "a", shm_name = mori::shared_name(shared), token = token
  ))
  responses <- list(
    app$data("/x.txt"),
    app$data("/x.txt", "HEAD"),
    app$data("/x.txt", range = "bytes=0-3"),
    app$data("/x.txt", "HEAD", range = "bytes=0-3"),
    app$data("/x.txt", range = "bytes=50-"),
    app$data("/a.arrow")
  )
  for (res in responses) {
    expect_equal(res$headers[["Cache-Control"]], "no-store")
    expect_equal(res$headers[["Referrer-Policy"]], "no-referrer")
    expect_equal(res$headers[["Access-Control-Allow-Origin"]], "*")
  }
  expect_equal(rawToChar(responses[[6]]$body), "arrow bytes")
  expect_equal(
    responses[[6]]$headers[["Content-Type"]],
    "application/vnd.apache.arrow.stream"
  )
})

test_that("whole files are served with GET and HEAD", {
  app <- app_with_file()
  get <- app$data("/x.txt")
  expect_equal(readBin(get$body$file, "raw", 100), charToRaw("0123456789"))
  expect_equal(get$headers[["Content-Length"]], "10")
  head <- app$data("/x.txt", "HEAD")
  expect_equal(head$status, 200L)
  expect_equal(head$headers[["Content-Length"]], "10")
  expect_length(head$body, 0)
})

test_that("ranges return the requested bytes", {
  app <- app_with_file()
  cases <- list(
    # range, body, Content-Range
    c("bytes=2-5", "2345", "bytes 2-5/10"),
    c("bytes=0-0", "0", "bytes 0-0/10"),
    c("bytes=7-", "789", "bytes 7-9/10"),
    c("bytes=-3", "789", "bytes 7-9/10"),
    c("bytes=-99", "0123456789", "bytes 0-9/10"),
    c("bytes=2-999", "23456789", "bytes 2-9/10"), # more than there is
    c("bytes=9-9", "9", "bytes 9-9/10"),
    c(" bytes = 0 - 4 ", "01234", "bytes 0-4/10")
  )
  for (case in cases) {
    res <- app$data("/x.txt", range = case[1])
    expect_equal(res$status, 206L, info = case[1])
    expect_equal(rawToChar(res$body), case[2], info = case[1])
    expect_equal(res$headers[["Content-Range"]], case[3], info = case[1])
    expect_equal(res$headers[["Content-Length"]], as.character(nchar(case[2])))
    head <- app$data("/x.txt", "HEAD", range = case[1])
    expect_equal(head$status, 206L)
    expect_equal(head$headers[["Content-Range"]], case[3])
    expect_length(head$body, 0)
  }
})

test_that("unusable ranges are refused and report the file size", {
  app <- app_with_file()
  for (range in c(
    "bytes=10-", "bytes=10-20", "bytes=5-2", "bytes=-0", "bytes=-",
    "bytes=0-1,4-5", "lines=0-1", "nonsense"
  )) {
    res <- app$data("/x.txt", range = range)
    expect_equal(res$status, 416L, info = range)
    expect_equal(res$headers[["Content-Range"]], "bytes */10", info = range)
  }
})

test_that("large positions are written out in full", {
  app <- app_with_file(strrep("x", 200001))
  res <- app$data("/x.txt", range = "bytes=100000-100001")
  expect_equal(res$headers[["Content-Range"]], "bytes 100000-100001/200001")
  expect_equal(
    app_with_file(strrep("x", 1e5))$data("/x.txt")$headers[["Content-Length"]],
    "100000"
  )
})

test_that("GET is limited to max_chunk, HEAD reports the full length", {
  app <- app_with_file(max_chunk = 5)
  get <- app$data("/x.txt", range = "bytes=0-")
  expect_equal(rawToChar(get$body), "01234")
  expect_equal(get$headers[["Content-Range"]], "bytes 0-4/10")
  # DuckDB-Wasm takes the file size from this response
  head <- app$data("/x.txt", "HEAD", range = "bytes=0-")
  expect_equal(head$headers[["Content-Length"]], "10")
})

test_that("a file that is gone gives the ordinary 404 and one log line", {
  app <- new_app()
  path <- file_with("soon gone")
  app$register("/x.txt", list(type = "file", layer_id = "x", path = path, token = token))
  unlink(path)
  for (i in 1:3) expect_identical(app$data("/x.txt"), not_found)
  expect_equal(log_count(app, "Backing file gone"), 1)
  expect_false(grepl(token, app$log(), fixed = TRUE))
})

test_that("unusable records give a 404, failures a 500 without details", {
  app <- new_app()
  for (record in list(
    list(layer_id = "x", token = token),
    list(type = "unknown", layer_id = "x", token = token)
  )) {
    app$register("/x", record)
    expect_identical(app$data("/x"), not_found)
  }
  memory <- list(
    type = "mori", layer_id = "x", shm_name = "/no_such_memory", token = token
  )
  app$register("/x", memory)
  expect_identical(app$data("/x"), not_found)

  app$register("/x", list(type = "file", layer_id = "x", path = 5, token = token))
  res <- app$data("/x")
  expect_equal(res$status, 500L)
  expect_equal(res$body, "Internal Server Error")
  expect_match(app$log(), "Data Request Error: invalid 'file' argument")
  expect_false(grepl(token, app$log(), fixed = TRUE))
})

test_that("shared memory that is gone gives a 404, logged once", {
  app <- new_app()
  # From an R process that has ended. Memory that this process has mapped
  # itself can stay available for a while: mori 0.3.0 keeps recent mappings.
  name <- callr::r(function() mori::shared_name(mori::share(as.raw(1:100))))
  app$register("/x", list(
    type = "mori", layer_id = "x", shm_name = name, token = token
  ))
  for (i in 1:3) expect_identical(app$data("/x"), not_found)
  expect_equal(log_count(app, "Shared memory gone"), 1)
  expect_match(app$log(), name, fixed = TRUE)
})
