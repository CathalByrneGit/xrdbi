#' Structured selections: the only thing that crosses a network
#'
#' `xr_spec()` builds a selection in the shape of [xrdbi::xr_query()]:
#' a dataset ID from the server's registry, one variable, and `sel`,
#' `isel` and `method`. It never carries Python. Times in `sel` (`Date`,
#' `POSIXct`) become ISO strings in UTC.
#'
#' `xr_spec_compile()` is the server's side: it validates a spec (parsed
#' from JSON) against the dataset's variables and dimensions and the value
#' rules, then compiles it with [xrdbi::xr_query()]. It refuses anything
#' else with a classed error carrying an HTTP status.
#'
#' Value rules: a `sel` value is 1 or 2 finite numbers, or 1 or 2 ISO
#' times (`YYYY-MM-DD`, optionally `THH:MM[:SS]`); 2 values are an
#' inclusive range. An `isel` value is 1 or 2 non-negative integers
#' (zero-based, as in Python; 2 values are `slice(a, b)`). `method` may
#' only be `"nearest"`.
#'
#' @param dataset dataset ID
#' @param var variable name
#' @param sel,isel named lists, see Details
#' @param method `NULL` or `"nearest"`
#' @return `xr_spec()`: a list. `xr_spec_compile()`: a Python statement.
#' @export
xr_spec <- function(dataset, var, sel = NULL, isel = NULL, method = NULL) {
  wire <- function(v) {
    if (inherits(v, "POSIXct")) return(format(v, "%Y-%m-%dT%H:%M:%S", tz = "UTC"))
    if (inherits(v, "Date")) return(format(v, "%Y-%m-%d"))
    v
  }
  spec <- list(dataset = dataset, var = var,
               sel = if (length(sel)) lapply(sel, wire),
               isel = if (length(isel)) lapply(isel, as.integer),
               method = method)
  spec[!vapply(spec, is.null, TRUE)]
}

#' @rdname xr_spec
#' @param spec a parsed spec (named list)
#' @param vars named list: each variable of the dataset and its dimensions
#' @export
xr_spec_compile <- function(spec, vars) {
  if (!is.list(spec)) bad(400L, "the request must be a JSON object")
  extra <- setdiff(names(spec), c("dataset", "var", "sel", "isel", "method"))
  if (length(extra)) bad(400L, "unknown field: ", extra[1])
  var <- spec$var
  if (!is.character(var) || length(var) != 1L || !var %in% names(vars))
    bad(400L, "unknown variable")
  dims <- unlist(vars[[var]])
  for (k in c(names(spec$sel), names(spec$isel)))
    if (!k %in% dims) bad(400L, "unknown dimension")
  if (length(spec$sel) && is.null(names(spec$sel))) bad(400L, "sel must be an object")
  if (length(spec$isel) && is.null(names(spec$isel))) bad(400L, "isel must be an object")
  sel <- if (length(spec$sel)) Map(check_sel, spec$sel, names(spec$sel))
  isel <- if (length(spec$isel)) Map(check_isel, spec$isel, names(spec$isel))
  method <- spec$method
  if (!is.null(method) && !identical(method, "nearest"))
    bad(400L, "method must be 'nearest'")
  xrdbi::xr_query(vars = var, sel = sel, isel = isel, method = method)
}

iso_re <- "^[0-9]{4}-[0-9]{2}-[0-9]{2}(T[0-9]{2}:[0-9]{2}(:[0-9]{2})?)?$"
check_sel <- function(v, d) {
  if (is.list(v)) v <- unlist(v)
  if (is.numeric(v) && length(v) %in% 1:2 && all(is.finite(v))) return(as.numeric(v))
  if (is.character(v) && length(v) %in% 1:2 && all(grepl(iso_re, v)))
    return(as.POSIXct(sub("T", " ", v), tz = "UTC"))
  bad(400L, "sel$", d, ": give 1 or 2 numbers or ISO times")
}
check_isel <- function(v, d) {
  if (is.list(v)) v <- unlist(v)
  if (is.numeric(v) && length(v) %in% 1:2 && all(is.finite(v)) &&
      all(v >= 0 & v == round(v) & v < 2^31)) return(as.integer(v))
  bad(400L, "isel$", d, ": give 1 or 2 non-negative integers")
}

## a classed condition with an HTTP status
bad <- function(status, ...) stop(structure(
  class = c("xr_remote_bad", "error", "condition"),
  list(message = paste0(...), status = status, call = NULL)))
