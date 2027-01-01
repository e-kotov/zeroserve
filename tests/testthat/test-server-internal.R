test_that(".zs_urandom_bytes reads the system CSPRNG", {
  skip_if_not(file.exists("/dev/urandom"), "no /dev/urandom on this platform")

  # Regression guard: file("/dev/urandom", "rb") without `raw = TRUE` signals a
  # "not a regular file" warning, which silently diverted every token away from
  # the system CSPRNG.
  bytes <- zeroserve:::.zs_urandom_bytes(16L)
  expect_true(is.raw(bytes))
  expect_length(bytes, 16L)
})

test_that(".zs_random_token leaves the caller's RNG stream untouched", {
  set.seed(42)
  runif(1)
  before <- .Random.seed
  zeroserve:::.zs_random_token()
  expect_identical(.Random.seed, before)
})

test_that(".zs_random_token returns unpredictable hex tokens", {
  # There is no weak fallback left, so a token is never accompanied by a
  # "no cryptographic random source" warning.
  expect_warning(token <- zeroserve:::.zs_random_token(), regexp = NA)
  expect_match(token, "^[0-9a-f]{32}$")
  expect_false(identical(token, zeroserve:::.zs_random_token()))

  # Unlike the seeded `rlang::hash(runif(1))` idiom, resetting R's RNG must not
  # reproduce a token.
  set.seed(1)
  a <- zeroserve:::.zs_random_token()
  set.seed(1)
  b <- zeroserve:::.zs_random_token()
  expect_false(identical(a, b))
})

test_that(".zs_public_url honours zeroserve.base_url", {
  token <- strrep("a", 32L)
  old <- options(zeroserve.base_url = "https://workbench.example.com/p/9c1f")
  on.exit(options(old), add = TRUE)

  expect_equal(
    zeroserve:::.zs_public_url(8080L, token, "/layer.arrow"),
    paste0("https://workbench.example.com/p/9c1f/", token, "/layer.arrow")
  )

  # A trailing slash must not produce a doubled separator.
  options(zeroserve.base_url = "https://workbench.example.com/p/9c1f/")
  expect_equal(
    zeroserve:::.zs_public_url(8080L, token, "/layer.arrow"),
    paste0("https://workbench.example.com/p/9c1f/", token, "/layer.arrow")
  )
})

test_that(".zs_public_url ignores an unusable zeroserve.base_url", {
  token <- strrep("c", 32L)
  old <- options(zeroserve.base_url = NA_character_)
  on.exit(options(old), add = TRUE)

  # NA passes nzchar(), so it has to be rejected explicitly.
  expect_equal(
    zeroserve:::.zs_public_url(8080L, token, "/layer.arrow"),
    paste0("http://127.0.0.1:8080/", token, "/layer.arrow")
  )

  # Surrounding whitespace must not leak into the URL.
  options(zeroserve.base_url = "  https://ex.org/zs  ")
  expect_equal(
    zeroserve:::.zs_public_url(8080L, token, "/layer.arrow"),
    paste0("https://ex.org/zs/", token, "/layer.arrow")
  )
})

test_that("an unusable zeroserve.base_url stops with a clear error", {
  old <- options(zeroserve.base_url = NULL)
  on.exit(options(old), add = TRUE)
  for (bad in list(
    "example.org/zs", "ftp://example.org", "https://", "https://ex.org/?a=1",
    "https://ex.org/#x", "https://ex.org/a b", 8080, c("https://a.org", "https://b.org")
  )) {
    options(zeroserve.base_url = bad)
    expect_error(
      zeroserve:::.zs_public_url(8080L, strrep("a", 32L), "/layer.arrow"),
      "zeroserve.base_url"
    )
  }
})

test_that("RStudio Server URLs are translated, or the user is warned", {
  skip_if_not_installed("rstudioapi")
  old <- options(zeroserve.base_url = NULL)
  on.exit(options(old), add = TRUE)
  token <- strrep("a", 32L)
  local_url <- paste0("http://127.0.0.1:8080/", token, "/layer.arrow")
  url_for <- function(translate, mode) {
    testthat::local_mocked_bindings(
      isAvailable = function(...) TRUE,
      versionInfo = function() list(mode = mode),
      translateLocalUrl = translate,
      .package = "rstudioapi"
    )
    zeroserve:::.zs_public_url(8080L, token, "/layer.arrow")
  }

  proxied <- paste0("https://rstudio.example.org/p/ab12/", token, "/layer.arrow")
  expect_equal(url_for(function(...) proxied, "server"), proxied)

  # Desktop: the local address is right and needs no warning
  expect_warning(
    expect_equal(url_for(function(url, ...) url, "desktop"), local_url),
    regexp = NA
  )
  # Server: a local address is a dead link in the user's browser
  expect_warning(url_for(function(url, ...) url, "server"), "did not translate")
  expect_warning(url_for(function(...) stop("no proxy"), "server"), "did not translate")
})

test_that(".zs_resource_path gives paths that are safe in a URL", {
  path <- zeroserve:::.zs_resource_path
  expect_equal(path("layer_1", "arrow"), "/layer_1.arrow")
  expect_equal(path("my layer", "txt"), "/my%20layer.txt")
  expect_equal(path("a?b#c%d", "txt"), "/a%3Fb%23c%25d.txt")
  expect_equal(path("M\u00fcnchen"), "/M%C3%BCnchen")
  expect_equal(path("group/layer", "arrow"), "/group/layer.arrow")
  expect_equal(path(""), "/")
  expect_equal(path("a..b/.c", "txt"), "/a..b/.c.txt")
  for (bad in c("..", ".", "a/../b", "../b", "a/..")) {
    expect_error(path(bad), "path part")
  }
  for (bad in list(NA_character_, c("a", "b"), 1, NULL)) {
    expect_error(path(bad), "single string")
  }
})

test_that(".zs_public_url falls back to the loopback address", {
  skip_if(
    requireNamespace("rstudioapi", quietly = TRUE) &&
      isTRUE(tryCatch(rstudioapi::isAvailable(), error = function(e) FALSE)),
    "RStudio URL translation is active in this session"
  )

  old <- options(zeroserve.base_url = NULL)
  on.exit(options(old), add = TRUE)
  token <- strrep("b", 32L)

  expect_equal(
    zeroserve:::.zs_public_url(8080L, token, "/layer.arrow"),
    paste0("http://127.0.0.1:8080/", token, "/layer.arrow")
  )
})
