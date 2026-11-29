#' Query an xrdbi.remote server
#'
#' `xr_remote()` describes a server; `xr_remote_datasets()` lists what it
#' serves; `xr_remote_get()` sends one structured selection and returns
#' its rows, the same data frame `dbGetQuery()` gives on a local
#' connection. The default `format = "arrays"` fetches coordinates and
#' values and builds the rows here, which moves far fewer bytes than
#' `"rows"` (for a 9.3M-cell slab, 37 MB instead of 299 MB).
#'
#' @param url the server, e.g. `"http://127.0.0.1:8080"`
#' @param token bearer token, if the server requires one
#' @param tls a [nanonext::tls_config()] for HTTPS
#' @return `xr_remote()`: an `xr_remote`. `xr_remote_datasets()`: a list.
#'   `xr_remote_get()`: a data frame.
#' @export
xr_remote <- function(url, token = NULL, tls = NULL)
  structure(list(url = sub("/+$", "", url), token = token, tls = tls), class = "xr_remote")

#' @export
print.xr_remote <- function(x, ...) { cat("<xr_remote>", x$url, "\n"); invisible(x) }

#' @rdname xr_remote
#' @param remote an `xr_remote`
#' @export
xr_remote_datasets <- function(remote) {
  r <- nanonext::ncurl(paste0(remote$url, "/datasets"), tls = remote$tls)
  check_status(r)
  jsonlite::fromJSON(r$data, simplifyVector = FALSE)
}

#' @rdname xr_remote
#' @inheritParams xr_spec
#' @param format `"arrays"` (default) or `"rows"`
#' @export
xr_remote_get <- function(remote, dataset, var, sel = NULL, isel = NULL,
                          method = NULL, format = c("arrays", "rows")) {
  format <- match.arg(format)
  body <- jsonlite::toJSON(xr_spec(dataset, var, sel, isel, method),
                           auto_unbox = TRUE, digits = NA)
  r <- nanonext::ncurl(paste0(remote$url, if (format == "arrays") "/arrays" else "/query"),
    convert = FALSE, method = "POST", tls = remote$tls, data = body,
    headers = c("Content-Type" = "application/json",
                if (!is.null(remote$token)) c(Authorization = paste("Bearer", remote$token))))
  check_status(r)
  if (format == "arrays") xr_arrays_to_rows(r$data)
  else as.data.frame(nanoarrow::read_nanoarrow(r$data))
}

#' Build rows from the arrays format
#'
#' The client half of the arrays format: a JSON header, one Arrow IPC
#' frame per 1-D coordinate and one for the values, each prefixed by its
#' length. Rows are built with `rep()` over the coordinates, as xrdbi
#' builds them, so the result is identical to `dbGetQuery()`. (xrdbi does
#' not yet export its renderer; when it does, this should call it.)
#'
#' @param x raw vector, the body of a `/arrays` response
#' @return a data frame
#' @export
xr_arrays_to_rows <- function(x) {
  fr <- split_frames(x)
  m <- jsonlite::fromJSON(rawToChar(fr[[1]]))
  col <- function(b) as.data.frame(nanoarrow::read_nanoarrow(b))[[1]]
  cn <- setdiff(m$order, m$var)
  coords <- stats::setNames(lapply(seq_along(cn), function(k) col(fr[[k + 1L]])), cn)
  render_rows(m$var, m$dims, m$shape, m$order, coords, col(fr[[length(fr)]]))
}

## arrays -> xarray's long form, columns in `order` (which names the
## variable itself: a DataArray's value comes last, a Dataset's before its
## non-dimension coordinates); coordinates repeated with rep(), values flat
## in C order. Shared by the HTTP client and the mizu transport.
render_rows <- function(var, dims, shape, order, coords, values) {
  dims <- unlist(dims); order <- unlist(order)
  if (!var %in% order) order <- c(order, var)
  shape <- as.numeric(unlist(shape)); n <- prod(shape); out <- list()
  for (nm in order) {
    if (nm == var) { out[[var]] <- values; next }
    v <- coords[[nm]]; i <- match(nm, dims)
    out[[nm]] <- if (is.na(i)) rep(v, n) else
      rep(rep(v, each = prod(shape[-seq_len(i)])), times = prod(shape[seq_len(i - 1)]))
  }
  as.data.frame(out, check.names = FALSE)
}

split_frames <- function(x) {
  out <- list(); i <- 1L
  while (i <= length(x)) {
    n <- readBin(x[i:(i + 7L)], "double", endian = "little"); i <- i + 8L
    out[[length(out) + 1L]] <- x[i:(i + n - 1L)]; i <- i + n
  }
  out
}

check_status <- function(r) {
  if (identical(r$status, 200L)) return(invisible(r))
  msg <- if (is.raw(r$data)) rawToChar(r$data) else if (is.character(r$data)) r$data else ""
  if (is.null(r$status) || !is.numeric(r$status))
    stop("server unreachable: ", format(r$data), call. = FALSE)
  stop(structure(class = c("xr_remote_http_error", "error", "condition"),
    list(message = sprintf("HTTP %d: %s", r$status, msg), status = r$status, call = NULL)))
}
