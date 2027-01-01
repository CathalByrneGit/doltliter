# A Git-pane-style gadget for a DoltLite connection.
#
# This deliberately runs in the caller's R process, on the caller's connection,
# rather than as a background job watching the file. A second connection is not
# equivalent: branches are per connection, so a background pane would report
# its own branch rather than yours and could commit onto the wrong one; it is
# blind to anything inside an open transaction; and it cannot write at all
# while you hold one. Being an on-demand gadget is the honest shape for this.

# Find the one open DoltLite connection in `env`.
#
# Kept separate from the gadget so it can be tested without Shiny. Returns the
# connection, or throws describing what it found -- ambiguity is an error
# rather than a guess, because picking the wrong connection here means acting
# on the wrong database.
doltlite_find_connection <- function(env = globalenv()) {
  nms <- ls(env)
  hits <- character()
  for (nm in nms) {
    obj <- tryCatch(get(nm, envir = env), error = function(e) NULL)
    if (methods::is(obj, "DoltliteConnection") && dbIsValid(obj)) {
      hits <- c(hits, nm)
    }
  }
  if (length(hits) == 0L) {
    stop("no open DoltliteConnection found; pass one as `con`", call. = FALSE)
  }
  if (length(hits) > 1L) {
    stop(sprintf(
      "found %d open connections (%s); pass the one you want as `con`",
      length(hits), paste(hits, collapse = ", ")
    ), call. = FALSE)
  }
  get(hits[[1L]], envir = env)
}

# shiny, miniUI and DT are Suggests: this is one optional entry point in a
# package whose job is to be a DBI backend, and most users never open it.
DOLTLITE_PANE_PKGS <- c("shiny", "miniUI", "DT")

doltlite_require_shiny <- function() {
  missing <- DOLTLITE_PANE_PKGS[
    !vapply(DOLTLITE_PANE_PKGS, requireNamespace, logical(1), quietly = TRUE)
  ]
  if (length(missing)) {
    listed <- if (length(missing) == 1L) {
      missing
    } else {
      paste(paste(missing[-length(missing)], collapse = ", "),
            "and", missing[[length(missing)]])
    }
    stop(sprintf(
      "dolt_pane() needs %s. Install with:\n  install.packages(c(%s))",
      listed, paste(sprintf('"%s"', missing), collapse = ", ")
    ), call. = FALSE)
  }
  invisible(TRUE)
}

# Tables with uncommitted changes, newest listing first. Returns a zero-row
# frame rather than NULL when the working set is clean, so callers can treat
# the shape uniformly.
doltlite_pane_status <- function(con) {
  st <- dolt_status(con)
  if (is.null(st) || nrow(st) == 0L) {
    return(data.frame(table_name = character(), staged = integer(),
                      status = character(), stringsAsFactors = FALSE))
  }
  st
}

# Shared DT options. A gadget pane is short and narrow, so the table has to
# scroll horizontally rather than wrap, and the usual DataTables chrome
# (length menu, "Showing 1 to n of m", a pager for one page) costs more room
# than it earns.
doltlite_pane_dt <- function(df, page_length = 8L, ...,
                             options = list()) {
  DT::datatable(
    df,
    rownames = FALSE,
    class = "compact stripe hover nowrap",
    options = utils::modifyList(list(
      scrollX = TRUE,
      pageLength = page_length,
      lengthChange = FALSE,
      searching = FALSE,
      info = FALSE,
      dom = if (nrow(df) > page_length) "tp" else "t"
    ), options),
    ...
  )
}

# Most changed rows the pane will lay out for one table.
DOLTLITE_PANE_ROWS <- 500L

doltlite_pane_format <- function(x) {
  if (is.list(x)) {
    return(vapply(x, function(v) {
      if (is.null(v)) "NULL" else sprintf("<blob, %d bytes>", length(v))
    }, character(1)))
  }
  out <- if (is.numeric(x)) {
    trimws(format(x, digits = 15L, scientific = FALSE, drop0trailing = TRUE))
  } else {
    as.character(x)
  }
  out[is.na(x)] <- "NULL"
  out
}

# Primary key columns, in key order. character() for a keyless table, or one
# that no longer exists in the working set.
doltlite_pane_pk <- function(con, table) {
  tryCatch(
    dbGetQuery(
      con,
      "SELECT name FROM pragma_table_info(?) WHERE pk > 0 ORDER BY pk",
      params = list(table)
    )$name,
    error = function(e) character()
  )
}

# "id 2" for a keyed table, "row 3" when there is nothing to name a row by.
doltlite_pane_row_labels <- function(df, pk) {
  if (!length(pk) || !all(pk %in% names(df))) {
    return(sprintf("row %d", seq_len(nrow(df))))
  }
  parts <- lapply(pk, function(k) paste(k, doltlite_pane_format(df[[k]])))
  do.call(paste, c(parts, sep = ", "))
}

doltlite_pane_no_cells <- function() {
  data.frame(row = character(), column = character(), change = character(),
             before = character(), after = character(),
             stringsAsFactors = FALSE)
}

# One line per changed value.
#
# `old` and `new` are row-aligned frames: row i of each describes the same row,
# and `type[i]` says what happened to it. A side-by-side layout of every column
# pushes the values that actually differ off the screen; this one only ever
# needs five columns however wide the table is.
doltlite_pane_cells <- function(old, new, type, labels, pk = character()) {
  n <- length(type)
  if (n == 0L) return(doltlite_pane_no_cells())
  cols <- union(names(new), names(old))
  # The key already names the row, so repeating it for every added or removed
  # row says nothing -- unless the key is all the table has.
  skip_key <- length(setdiff(cols, pk)) > 0L
  side <- function(df, col) {
    if (col %in% names(df)) doltlite_pane_format(df[[col]]) else rep("NULL", n)
  }
  pieces <- lapply(cols, function(col) {
    before <- side(old, col)
    after <- side(new, col)
    keep <- ifelse(type == "modified", before != after,
                   !(skip_key & col %in% pk))
    keep <- keep & ifelse(type == "added", col %in% names(new),
                          ifelse(type == "removed", col %in% names(old), TRUE))
    before[type == "added"] <- "\u2014"
    after[type == "removed"] <- "\u2014"
    data.frame(i = seq_len(n), row = labels, column = rep(col, n),
               change = type, before = before, after = after,
               stringsAsFactors = FALSE)[keep, , drop = FALSE]
  })
  out <- do.call(rbind, pieces)
  if (is.null(out) || nrow(out) == 0L) return(doltlite_pane_no_cells())
  out <- out[order(out$i), setdiff(names(out), "i"), drop = FALSE]
  rownames(out) <- NULL
  out
}

# Turn dolt_table_diff()'s from_/to_ column pairs into changed values. The
# commit columns are dropped: both endpoints are already fixed.
doltlite_pane_diff_cells <- function(d, pk = character()) {
  if (is.null(d) || nrow(d) == 0L) return(doltlite_pane_no_cells())
  meta <- c("to_commit", "from_commit", "to_commit_date", "from_commit_date")
  pick <- function(prefix) {
    nm <- setdiff(grep(paste0("^", prefix), names(d), value = TRUE), meta)
    out <- d[, nm, drop = FALSE]
    names(out) <- sub(paste0("^", prefix), "", nm)
    out
  }
  old <- pick("from_")
  new <- pick("to_")
  type <- as.character(d$diff_type)
  # A removed row only has a key on the old side.
  labels <- ifelse(type == "removed",
                   doltlite_pane_row_labels(old, pk),
                   doltlite_pane_row_labels(new, pk))
  doltlite_pane_cells(old, new, type, labels, pk)
}

# Compare two whole tables, for the case the engine cannot diff: a rename.
doltlite_pane_compare <- function(old, new, pk = character()) {
  keyed <- length(pk) > 0L && all(pk %in% names(old)) && all(pk %in% names(new))
  identity <- function(df, cols) {
    if (nrow(df) == 0L) return(character())
    parts <- lapply(cols, function(k) doltlite_pane_format(df[[k]]))
    make.unique(do.call(paste, c(parts, sep = "\r")))
  }
  cols <- if (keyed) pk else intersect(names(old), names(new))
  a <- identity(old, cols)
  b <- identity(new, cols)
  removed <- which(!a %in% b)
  added <- which(!b %in% a)
  both <- which(b %in% a)
  part <- function(o, n, type) {
    labelled <- if (type == "removed") o else n
    doltlite_pane_cells(o, n, rep(type, nrow(labelled)),
                        doltlite_pane_row_labels(labelled, pk), pk)
  }
  rbind(
    part(old[match(b[both], a), , drop = FALSE],
         new[both, , drop = FALSE], "modified"),
    part(old[removed, , drop = FALSE], old[removed, , drop = FALSE],
         "removed"),
    part(new[added, , drop = FALSE], new[added, , drop = FALSE], "added")
  )
}

# The changed tables, one entry each. dolt_status() returns two rows for a
# table with both staged and unstaged work.
doltlite_pane_changes <- function(con) {
  st <- doltlite_pane_status(con)
  tables <- unique(st$table_name)
  status <- vapply(tables, function(t) {
    mine <- st[st$table_name == t, , drop = FALSE]
    text <- paste(unique(mine$status), collapse = ", ")
    if (length(unique(mine$staged)) > 1L) {
      text <- paste0(text, " (partly staged)")
    }
    text
  }, character(1), USE.NAMES = FALSE)
  data.frame(table_name = tables, status = status, stringsAsFactors = FALSE)
}

# pragma_table_info() for a CREATE TABLE statement. The engine reports a
# table's old definition only as SQL, and building it in a throwaway in-memory
# database reads the columns without parsing that SQL by hand.
doltlite_pane_columns <- function(statement, table) {
  scratch <- dbConnect(Doltlite(), ":memory:")
  on.exit(dbDisconnect(scratch), add = TRUE)
  dbExecute(scratch, statement)
  dbGetQuery(scratch, "SELECT name, pk FROM pragma_table_info(?)",
             params = list(table))
}

# The primary key a table had at HEAD, for one that has since been dropped.
doltlite_pane_head_pk <- function(con, table) {
  tryCatch({
    sd <- dbGetQuery(con, "SELECT * FROM dolt_schema_diff('HEAD', 'WORKING')")
    statement <- sd$from_create_statement[sd$from_table_name == table][[1L]]
    cols <- doltlite_pane_columns(statement, table)
    cols$name[cols$pk > 0L][order(cols$pk[cols$pk > 0L])]
  }, error = function(e) character())
}

# Which columns a table has gained or lost since HEAD.
doltlite_pane_schema_change <- function(con, table) {
  none <- list(changed = FALSE, added = character(), removed = character())
  sd <- dbGetQuery(con, "SELECT * FROM dolt_schema_diff('HEAD', 'WORKING')")
  sd <- sd[sd$to_table_name == table & sd$from_table_name == table, ,
           drop = FALSE]
  if (nrow(sd) == 0L) return(none)
  tryCatch({
    was <- doltlite_pane_columns(sd$from_create_statement[[1L]], table)$name
    is_now <- doltlite_pane_columns(sd$to_create_statement[[1L]], table)$name
    list(changed = TRUE, added = setdiff(is_now, was),
         removed = setdiff(was, is_now))
  }, error = function(e) list(changed = TRUE, added = character(),
                              removed = character()))
}

# What to show for one changed table: `notes` are sentences about the table as
# a whole, `cells` the changed values.
doltlite_pane_diff <- function(con, table, status,
                               limit = DOLTLITE_PANE_ROWS) {
  view <- function(cells, notes = character()) {
    list(notes = notes, cells = cells)
  }
  read <- function(name, suffix = "") {
    dbGetQuery(con, sprintf("SELECT * FROM %s%s",
                            as.character(dbQuoteIdentifier(con, name)), suffix))
  }
  at_head <- function(name, suffix = "") {
    read(paste0("dolt_at_", name), paste0("('HEAD')", suffix))
  }
  capped <- sprintf(" LIMIT %d", limit + 1L)
  truncate <- function(df, notes) {
    if (nrow(df) > limit) {
      notes <- c(notes, sprintf("Showing the first %d rows.", limit))
      df <- df[seq_len(limit), , drop = FALSE]
    }
    list(df = df, notes = notes)
  }

  tryCatch({
    if (grepl("renamed", status) && grepl(" -> ", table, fixed = TRUE)) {
      names_ <- strsplit(table, " -> ", fixed = TRUE)[[1L]]
      old <- truncate(at_head(names_[[1L]], capped), character())
      new <- truncate(read(names_[[2L]], capped), old$notes)
      cells <- doltlite_pane_compare(old$df, new$df,
                                     doltlite_pane_pk(con, names_[[2L]]))
      note <- sprintf("Renamed from '%s' to '%s'.", names_[[1L]], names_[[2L]])
      if (nrow(cells) == 0L) note <- paste(note, "No row values changed.")
      return(view(cells, c(note, unique(new$notes))))
    }

    pk <- doltlite_pane_pk(con, table)

    if (grepl("new table", status)) {
      new <- truncate(read(table, capped), "New table.")
      if (nrow(new$df) == 0L) {
        return(view(doltlite_pane_no_cells(), sprintf(
          "New table with no rows yet. Columns: %s.",
          paste(names(new$df), collapse = ", "))))
      }
      added <- rep("added", nrow(new$df))
      return(view(
        doltlite_pane_cells(new$df, new$df, added,
                            doltlite_pane_row_labels(new$df, pk), pk),
        new$notes))
    }

    d <- truncate(dolt_table_diff(con, table, from = "HEAD", to = "WORKING"),
                  character())
    if (grepl("deleted", status)) pk <- doltlite_pane_head_pk(con, table)
    cells <- doltlite_pane_diff_cells(d$df, pk)
    notes <- d$notes

    if (grepl("deleted", status)) {
      return(view(cells, c("Table deleted.", notes)))
    }
    schema <- doltlite_pane_schema_change(con, table)
    gained <- schema$added
    lost <- schema$removed
    if (length(gained)) {
      notes <- c(sprintf("Columns added: %s.",
                         paste(gained, collapse = ", ")), notes)
    }
    if (length(lost)) {
      notes <- c(sprintf("Columns removed: %s.",
                         paste(lost, collapse = ", ")), notes)
    }
    if (nrow(cells) == 0L && schema$changed &&
        !length(gained) && !length(lost)) {
      notes <- c("The table definition changed, but no row values did.", notes)
    }
    view(cells, notes)
  }, error = function(e) {
    view(doltlite_pane_no_cells(),
         paste("Could not show these changes:", conditionMessage(e)))
  })
}

doltlite_pane_diff_table <- function(cells) {
  if (is.null(cells) || nrow(cells) == 0L) {
    return(doltlite_pane_dt(data.frame(`No differences` = character(),
                                       check.names = FALSE)))
  }
  tbl <- doltlite_pane_dt(cells, page_length = 15L,
                          options = list(ordering = FALSE))
  # All three are at least 4.5:1 against the striped row background.
  DT::formatStyle(
    tbl, "change",
    color = DT::styleEqual(
      c("added", "modified", "removed"),
      c("#276749", "#855a00", "#b02a2a")
    ),
    fontWeight = "bold"
  )
}

doltlite_pane_branches_table <- function(br, current = NULL) {
  if (is.null(br) || nrow(br) == 0L) {
    return(doltlite_pane_dt(data.frame(`No branches` = character(),
                                       check.names = FALSE)))
  }
  current <- current %||% ""
  df <- data.frame(
    branch = ifelse(br$name == current, paste0(br$name, "  *"), br$name),
    last_commit = br$latest_commit_message,
    when = as.character(br$latest_commit_date),
    who = br$latest_committer,
    stringsAsFactors = FALSE
  )
  doltlite_pane_dt(df)
}

# The conflict relation puts every base_, our_ and their_ column side by side,
# which hides the values in dispute off screen. Lay them out one value per
# line instead, keeping only those at least one side changed.
doltlite_pane_conflict_cells <- function(cf, pk = character(),
                                         ours = "ours", theirs = "theirs") {
  out_names <- c("row", "column", "base", ours, theirs)
  empty <- stats::setNames(
    as.data.frame(rep(list(character()), 5L), stringsAsFactors = FALSE),
    out_names)
  if (is.null(cf) || nrow(cf) == 0L) return(empty)
  n <- nrow(cf)
  meta <- c("our_diff_type", "their_diff_type")
  pick <- function(prefix) {
    nm <- setdiff(grep(paste0("^", prefix), names(cf), value = TRUE), meta)
    out <- cf[, nm, drop = FALSE]
    names(out) <- sub(paste0("^", prefix), "", nm)
    out
  }
  base <- pick("base_")
  mine <- pick("our_")
  other <- pick("their_")
  kind <- function(col) {
    if (col %in% names(cf)) as.character(cf[[col]]) else rep("", n)
  }
  our_kind <- kind("our_diff_type")
  their_kind <- kind("their_diff_type")

  labels <- doltlite_pane_row_labels(base, pk)
  if (length(pk) && all(pk %in% names(base))) {
    # Both sides added the row: there is no base to take a key from.
    fresh <- our_kind == "added"
    labels[fresh] <- doltlite_pane_row_labels(mine, pk)[fresh]
  }

  cols <- names(mine)
  skip_key <- length(setdiff(cols, pk)) > 0L
  pieces <- lapply(cols, function(col) {
    b <- doltlite_pane_format(base[[col]])
    o <- doltlite_pane_format(mine[[col]])
    t <- doltlite_pane_format(other[[col]])
    b[our_kind == "added"] <- "\u2014"
    o[our_kind == "removed"] <- "(deleted)"
    t[their_kind == "removed"] <- "(deleted)"
    keep <- (o != b | t != b) & !(skip_key & col %in% pk)
    data.frame(i = seq_len(n), row = labels, column = rep(col, n),
               base = b, ours = o, theirs = t,
               stringsAsFactors = FALSE)[keep, , drop = FALSE]
  })
  out <- do.call(rbind, pieces)
  if (is.null(out) || nrow(out) == 0L) return(empty)
  out <- out[order(out$i), c("row", "column", "base", "ours", "theirs"),
             drop = FALSE]
  names(out) <- out_names
  rownames(out) <- NULL
  out
}

doltlite_pane_conflicts_table <- function(cf, pk = character(),
                                          ours = "ours", theirs = "theirs") {
  if (is.null(cf) || nrow(cf) == 0L) {
    return(doltlite_pane_dt(data.frame(`No conflicts` = character(),
                                       check.names = FALSE)))
  }
  cells <- doltlite_pane_conflict_cells(cf, pk, ours, theirs)
  tbl <- doltlite_pane_dt(cells, page_length = 10L,
                          options = list(ordering = FALSE))
  tbl <- DT::formatStyle(tbl, 4L, backgroundColor = "#eaf3ff")
  DT::formatStyle(tbl, 5L, backgroundColor = "#fff2e2")
}

# Run a merge and say what state it left behind.
#
# Kept out of the reactives because the sequencing is the fiddly part, and it
# is driven entirely by measured behaviour:
#
#   * A conflicting merge in autocommit is rolled back whole, so there is
#     nothing left to resolve. The merge therefore has to run inside a
#     transaction for conflicts to be inspectable at all.
#   * Whether a *clean* merge ends the transaction depended on the engine
#     (0.50 ended it, 0.51 does not). dolt_scalar() now reopens one the
#     engine closed, so the transaction this function opened is still open
#     afterwards on every version, and is committed here.
#   * A merge refused for a dirty working set leaves the transaction open, so
#     the error path has to roll back rather than assume it was unwound.
#
# Returns state: "blocked" (refused before starting), "failed" (the merge
# errored), "conflicted" (transaction still open, conflicts to resolve), or
# "merged" (done).
doltlite_pane_do_merge <- function(con, source) {
  if (doltlite_in_transaction(con)) {
    return(list(state = "blocked", message = paste(
      "A SQL transaction is already open on this connection.",
      "Commit or roll it back in the console first."
    )))
  }
  if (nrow(doltlite_pane_status(con)) > 0L) {
    return(list(state = "blocked", message = paste(
      "The working set has uncommitted changes.",
      "Commit them on the Changes tab before merging."
    )))
  }

  DBI::dbBegin(con)
  res <- tryCatch(dolt_merge(con, source), error = function(e) e)

  if (inherits(res, "error")) {
    if (doltlite_in_transaction(con)) {
      try(DBI::dbRollback(con), silent = TRUE)
    }
    return(list(state = "failed", message = conditionMessage(res)))
  }

  conflicted <- tryCatch(nrow(dolt_conflicts(con)) > 0L,
                         error = function(e) FALSE)
  if (conflicted) {
    return(list(state = "conflicted", message = paste(res, collapse = " ")))
  }

  if (doltlite_in_transaction(con)) {
    try(DBI::dbCommit(con), silent = TRUE)
  }
  list(state = "merged", message = paste(res, collapse = " "))
}

# The conflicted tables and how many conflicts each has.
#
# Same stable-shape contract as doltlite_pane_status(): a zero-row frame when
# there is nothing, so callers never branch on NULL.
doltlite_pane_conflicted <- function(con) {
  cf <- tryCatch(dolt_conflicts(con), error = function(e) NULL)
  if (is.null(cf) || nrow(cf) == 0L) {
    return(data.frame(table = character(), n = integer(),
                      stringsAsFactors = FALSE))
  }
  data.frame(table = as.character(cf[[1L]]), n = as.integer(cf[[2L]]),
             stringsAsFactors = FALSE)
}

# Detail rows for one conflicted table.
#
# The base/ours/theirs columns live in a per-table relation whose shape follows
# that table, so two conflicted tables genuinely cannot be stacked into one
# frame. Rather than fall back to a summary when there are several -- which
# showed less the more there was to look at -- this always answers for exactly
# one table, and the caller picks which.
doltlite_pane_conflict_detail <- function(con, table = NULL) {
  cf <- doltlite_pane_conflicted(con)
  if (nrow(cf) == 0L) return(NULL)
  if (is.null(table) || !table %in% cf$table) table <- cf$table[[1L]]
  dolt_conflicts_table(con, table)
}

# Finish a merge whose conflicts are resolved. dolt_commit() records the merge
# commit, but the transaction the gadget opened for the merge is still open
# afterwards -- on DoltLite 0.51, and on every version now that dolt_scalar()
# normalises it -- and it holds the database's single write lock. Committing
# only the Dolt side would clear the gadget's merge state while leaving the
# caller's connection locked.
doltlite_pane_commit_merge <- function(con, source) {
  dolt_commit(con, sprintf("Merge branch '%s'", source))
  if (doltlite_in_transaction(con)) DBI::dbCommit(con)
  invisible(TRUE)
}

# Abandon a conflicted merge. Rolling back is what undoes it: conflicts
# disappear, the rows return to their pre-merge values and is_merging clears.
doltlite_pane_abort_merge <- function(con) {
  if (doltlite_in_transaction(con)) {
    try(DBI::dbRollback(con), silent = TRUE)
  }
  invisible(TRUE)
}

doltlite_pane_log_table <- function(lg) {
  if (is.null(lg) || nrow(lg) == 0L) {
    return(doltlite_pane_dt(data.frame(`No commits yet` = character(),
                                       check.names = FALSE)))
  }
  doltlite_pane_dt(
    data.frame(
      commit = substr(lg$commit_hash, 1L, 8L),
      date = as.character(lg$date),
      committer = lg$committer,
      message = lg$message,
      stringsAsFactors = FALSE
    ),
    page_length = 12L
  )
}

#' A Git-pane-style gadget for a DoltLite connection
#'
#' Opens a Shiny gadget showing what a version-control pane should show: the
#' tables with uncommitted changes, the row-level diff for whichever you
#' select, the commit history, and a commit box.
#'
#' It runs in your R session, on the connection you give it. That is a
#' deliberate constraint rather than a simplification: branches in DoltLite are
#' per connection, so a pane holding its own connection would display its own
#' branch rather than yours, and committing from it could land your work on a
#' branch you are not on. It would also see nothing inside an open transaction,
#' and could not write while you held one. Running in-process avoids all three,
#' at the cost of blocking the console while the gadget is open.
#'
#' @param con a `DoltliteConnection`. If omitted, and exactly one open
#'   connection exists in `env`, that one is used; ambiguity is an error.
#' @param env environment to search when `con` is omitted.
#' @param viewer a Shiny viewer, passed to [shiny::runGadget()]. Defaults to
#'   RStudio's pane viewer when available.
#'
#' @return Invisibly, the connection it acted on.
#'
#' @section Committing:
#' The Commit button refuses while a SQL transaction is open. This is not
#' caution for its own sake: a Dolt commit includes everything written in that
#' transaction, so committing from the gadget mid-`dbBegin()` would record work
#' the console has not finished -- and the commit stays in the history even if
#' the console later rolls the transaction back. Commit or roll back first.
#'
#' `Commit all changes` runs `dolt_add("-A")`, which sweeps up every change in
#' the working set, not only the table you are looking at.
#'
#' @section Reading changes:
#' Changes are listed one value per line: the row, the column, and the value
#' before and after. Rows are named by their primary key. At most 500 changed
#' rows are shown for a table. Renamed tables, and columns added or removed, are
#' described above the values.
#'
#' @section Merging:
#' The Branches tab lists the branches, creates and switches between them, and
#' merges one into the branch this connection is on.
#'
#' Merges run inside a transaction, because they have to: DoltLite rolls a
#' conflicting merge back whole in autocommit mode, so there would be nothing
#' left to inspect or resolve. When a merge conflicts, the gadget keeps that
#' transaction open and shows, for each disputed value, the common ancestor and
#' what each branch has, with buttons named for the two branches to keep one,
#' then to commit the result or abort. Aborting rolls back, which restores the
#' rows and clears the merge.
#'
#' Conflicts are handled one table at a time. The conflict columns follow the
#' shape of the table they belong to, so several conflicted tables cannot share
#' a view; a picker lists them with their counts and the detail follows your
#' selection, and the two `Keep` buttons resolve the table you are looking at
#' rather than every conflicted one. Tables leave the list as they are
#' resolved, so it empties as you work through it.
#'
#' Two consequences worth knowing. A conflicted merge means an open
#' transaction on your connection, so finish or abort it before going back to
#' the console; closing the gadget asks first, then rolls it back rather than
#' stranding it. And
#' a merge is refused while the working set is dirty, since DoltLite requires
#' a clean one -- commit on the Changes tab first.
#'
#' Remotes are not wrapped here; use [dolt_push()] and [dolt_pull()].
#'
#' @seealso [dolt_status()], [dolt_table_diff()], [dolt_log()],
#'   [dolt_merge()], [dolt_conflicts()]
#' @export
#' @examples
#' \dontrun{
#' con <- DBI::dbConnect(doltliter::Doltlite(), "mydata.db")
#' dolt_pane(con)
#' }
dolt_pane <- function(con = NULL, env = parent.frame(), viewer = NULL) {
  doltlite_require_shiny()
  if (is.null(con)) con <- doltlite_find_connection(env)
  dolt_require_conn(con)
  dolt_require_versioned(con, "dolt_pane")

  if (is.null(viewer)) {
    viewer <- if (requireNamespace("rstudioapi", quietly = TRUE) &&
                  rstudioapi::isAvailable()) {
      shiny::paneViewer()
    } else {
      shiny::browserViewer()
    }
  }

  shiny::runGadget(
    doltlite_pane_ui(con),
    doltlite_pane_server(con),
    viewer = viewer
  )
  invisible(con)
}

#' @rdname dolt_pane
#' @export
dolt_pane_addin <- function() dolt_pane(env = globalenv())

# Muted text and the danger button are darker than Bootstrap's defaults so
# that both clear 4.5:1.
DOLTLITE_PANE_CSS <- "
.btn-danger { background-color: #b52b27; border-color: #a02622; }
.btn-danger:hover, .btn-danger:focus { background-color: #96231f; }
.pane-note { color: #444; margin: 4px 0; }
.pane-status { margin: 8px 0; font-weight: bold; }
"

doltlite_pane_ui <- function(con) {
  dbname <- tryCatch(dbGetInfo(con)$dbname, error = function(e) "?")

  status_line <- function(id) {
    shiny::div(role = "status", class = "pane-status", shiny::textOutput(id))
  }

  miniUI::miniPage(
    shiny::tags$head(
      shiny::tags$title("doltliter"),
      shiny::tags$script("document.documentElement.lang = 'en';"),
      shiny::tags$style(shiny::HTML(DOLTLITE_PANE_CSS))
    ),
    # The branch lives in the title bar so that every tab shows it.
    miniUI::gadgetTitleBar(
      shiny::tags$span(
        sprintf("%s \u00b7 ", basename(dbname)),
        shiny::textOutput("branch", inline = TRUE)
      ),
      left = miniUI::miniTitleBarButton("refresh", "Refresh"),
      right = miniUI::miniTitleBarButton("done", "Close", primary = TRUE)
    ),
    miniUI::miniTabstripPanel(
      id = "tab",
      miniUI::miniTabPanel(
        "Changes", icon = shiny::icon("table"),
        # fluidRow rather than fillRow: a fill container expands to the height
        # of the panel and pushes whatever follows it out of view, which hid
        # the commit box entirely.
        miniUI::miniContentPanel(
          scrollable = TRUE,
          shiny::fluidRow(
            shiny::column(4, shiny::uiOutput("table_picker")),
            shiny::column(
              8,
              shiny::strong("Uncommitted changes"),
              shiny::uiOutput("diff_note"),
              DT::DTOutput("diff")
            )
          ),
          shiny::hr(),
          shiny::fluidRow(
            shiny::column(
              8,
              shiny::textInput("msg", "Commit message", width = "100%")
            ),
            shiny::column(
              4,
              shiny::div(
                style = "margin-top: 25px;",
                shiny::actionButton("commit", "Commit all changes",
                                    class = "btn-primary", width = "100%")
              )
            )
          ),
          status_line("commit_msg")
        )
      ),
      miniUI::miniTabPanel(
        "Branches", icon = shiny::icon("code-branch"),
        miniUI::miniContentPanel(
          scrollable = TRUE,
          status_line("branch_msg"),
          # Above the branch list: while a merge is open it is the only thing
          # that needs doing.
          shiny::uiOutput("conflict_panel"),
          shiny::fluidRow(
            shiny::column(
              7,
              shiny::strong("Branches "),
              shiny::span("(* marks the current one)", class = "pane-note"),
              DT::DTOutput("branches")
            ),
            shiny::column(
              5,
              shiny::textInput("new_branch", "New branch name"),
              shiny::actionButton("create", "Create and switch to it",
                                  width = "100%"),
              shiny::hr(),
              shiny::uiOutput("branch_picker"),
              shiny::actionButton("checkout", "Switch to selected",
                                  width = "100%"),
              shiny::br(), shiny::br(),
              shiny::actionButton("merge", "Merge selected into current",
                                  class = "btn-primary", width = "100%")
            )
          )
        )
      ),
      miniUI::miniTabPanel(
        "History", icon = shiny::icon("clock"),
        miniUI::miniContentPanel(DT::DTOutput("log"))
      )
    )
  )
}

doltlite_pane_server <- function(con) {
  function(input, output, session) {
    # Everything reads through this, so one bump refreshes the whole gadget.
    tick <- shiny::reactiveVal(0)
    refresh <- function() tick(shiny::isolate(tick()) + 1)

    commit_note <- shiny::reactiveVal("")
    branch_note <- shiny::reactiveVal("")
    output$commit_msg <- shiny::renderText(commit_note())
    output$branch_msg <- shiny::renderText(branch_note())
    say <- function(txt) branch_note(txt)
    # A message describes the moment it was written; drop it once the user
    # has moved on.
    clear_notes <- function() {
      commit_note("")
      branch_note("")
    }
    shiny::observeEvent(input$tab, clear_notes())
    shiny::observeEvent(input$refresh, {
      clear_notes()
      refresh()
    })

    # Non-NULL while a conflicted merge is holding a transaction open.
    merging <- shiny::reactiveVal(NULL)

    current_branch <- function() {
      tryCatch(active_branch(con), error = function(e) "?")
    }

    changes <- shiny::reactive({
      tick()
      doltlite_pane_changes(con)
    })

    output$branch <- shiny::renderText({
      tick()
      current_branch()
    })

    ## Changes --------------------------------------------------------------

    # Keep the selection across a redraw when the entry is still there.
    keep <- function(previous, choices) {
      if (!is.null(previous) && previous %in% choices) previous else choices[[1L]]
    }

    output$table_picker <- shiny::renderUI({
      ch <- changes()
      if (nrow(ch) == 0L) {
        return(shiny::em("Working set is clean."))
      }
      shiny::radioButtons(
        "table", sprintf("Changed (%d)", nrow(ch)),
        choiceNames = sprintf("%s \u2014 %s", ch$table_name, ch$status),
        choiceValues = ch$table_name,
        selected = keep(shiny::isolate(input$table), ch$table_name)
      )
    })

    table_view <- shiny::reactive({
      ch <- changes()
      if (nrow(ch) == 0L) {
        return(list(notes = "Nothing to commit.", cells = NULL))
      }
      tbl <- keep(input$table, ch$table_name)
      doltlite_pane_diff(con, tbl, ch$status[ch$table_name == tbl])
    })

    output$diff_note <- shiny::renderUI({
      lapply(table_view()$notes, shiny::p, class = "pane-note")
    })

    output$diff <- DT::renderDT(doltlite_pane_diff_table(table_view()$cells))

    output$log <- DT::renderDT({
      tick()
      doltlite_pane_log_table(tryCatch(dolt_log(con), error = function(e) NULL))
    })

    shiny::observeEvent(input$commit, {
      msg <- trimws(input$msg %||% "")
      if (!nzchar(msg)) {
        commit_note("Enter a commit message first.")
        return()
      }
      if (!is.null(merging())) {
        commit_note(paste("A merge is in progress.",
                          "Finish or abort it on the Branches tab."))
        return()
      }
      # A Dolt commit takes everything written in the open transaction, so
      # committing here would record the console's unfinished work -- and a
      # later dbRollback() in the console would not take it back out.
      if (doltlite_in_transaction(con)) {
        commit_note(paste(
          "A SQL transaction is open. Committing would record its unfinished",
          "work, so close the pane and commit or roll back in the console."))
        return()
      }
      n <- nrow(doltlite_pane_changes(con))
      if (n == 0L) {
        commit_note("Nothing to commit.")
        return()
      }
      tryCatch({
        dolt_add(con)
        hash <- dolt_commit(con, msg)
        # Only cleared on success, so a failed commit keeps what was typed.
        shiny::updateTextInput(session, "msg", value = "")
        commit_note(sprintf("Committed %d table(s) as %s.",
                            n, substr(hash, 1L, 8L)))
      }, error = function(e) {
        commit_note(paste("Commit failed:", conditionMessage(e)))
      })
      refresh()
    })

    ## Branches -------------------------------------------------------------

    branches <- shiny::reactive({
      tick()
      tryCatch(dolt_branches(con), error = function(e) NULL)
    })

    output$branches <- DT::renderDT({
      doltlite_pane_branches_table(branches(), current_branch())
    })

    output$branch_picker <- shiny::renderUI({
      br <- branches()
      others <- setdiff(if (is.null(br)) character() else br$name,
                        current_branch())
      if (length(others) == 0L) {
        return(shiny::em("No other branches yet."))
      }
      shiny::selectInput(
        "other_branch", "Other branch", choices = others,
        selected = keep(shiny::isolate(input$other_branch), others))
    })

    busy <- function() {
      if (is.null(merging())) return(FALSE)
      say("Finish or abort the merge in progress first.")
      TRUE
    }

    shiny::observeEvent(input$create, {
      if (busy()) return()
      nm <- trimws(input$new_branch %||% "")
      if (!nzchar(nm)) {
        say("Enter a branch name first.")
        return()
      }
      tryCatch({
        dolt_checkout(con, nm, create = TRUE)
        shiny::updateTextInput(session, "new_branch", value = "")
        say(sprintf("Created and switched to '%s'.", nm))
      }, error = function(e) {
        say(paste("Could not create the branch:", conditionMessage(e)))
      })
      refresh()
    })

    shiny::observeEvent(input$checkout, {
      shiny::req(input$other_branch)
      if (busy()) return()
      tryCatch({
        dolt_checkout(con, input$other_branch)
        say(sprintf("Switched to '%s'.", input$other_branch))
      }, error = function(e) {
        say(paste("Could not switch:", conditionMessage(e)))
      })
      refresh()
    })

    shiny::observeEvent(input$merge, {
      shiny::req(input$other_branch)
      if (busy()) return()
      src <- input$other_branch
      into <- current_branch()
      res <- doltlite_pane_do_merge(con, src)
      if (identical(res$state, "conflicted")) merging(src)
      say(switch(res$state,
        conflicted = sprintf(paste(
          "Merging '%s' stopped on conflicts. Pick a side for each table,",
          "then commit the merge."), src),
        merged = if (grepl("^[0-9a-f]{40}$", res$message)) {
          sprintf("Merged '%s' into '%s' (%s).",
                  src, into, substr(res$message, 1L, 8L))
        } else if (grepl("up to date", res$message, ignore.case = TRUE)) {
          sprintf("'%s' already has everything in '%s'.", into, src)
        } else {
          sprintf("Merged '%s' into '%s'.", src, into)
        },
        failed = paste("Merge failed:", res$message),
        res$message
      ))
      refresh()
    })

    # The conflict panel only exists while a merge is open, so there is no way
    # to reach resolve or abort except from a genuinely conflicted state.
    output$conflict_panel <- shiny::renderUI({
      src <- merging()
      if (is.null(src)) return(NULL)
      into <- shiny::isolate(current_branch())
      button <- function(id, label, class = NULL) {
        shiny::column(3, shiny::actionButton(id, label, class = class,
                                             width = "100%"))
      }
      shiny::div(
        shiny::h4(sprintf("Merging '%s' into '%s'", src, into)),
        shiny::p("The merge holds a transaction open until you commit or",
                 "abort it."),
        shiny::fluidRow(
          shiny::column(3, shiny::uiOutput("conflict_table_picker")),
          shiny::column(9, DT::DTOutput("conflicts"))
        ),
        shiny::br(),
        shiny::fluidRow(
          button("resolve_ours", paste("Keep", into)),
          button("resolve_theirs", paste("Keep", src)),
          button("commit_merge", "Commit merge", "btn-primary"),
          button("abort_merge", "Abort merge", "btn-danger")
        ),
        shiny::hr()
      )
    })

    conflicted <- shiny::reactive({
      tick()
      doltlite_pane_conflicted(con)
    })

    # Mirrors the Changes tab: one row per thing needing attention, with the
    # detail on the right following the selection.
    output$conflict_table_picker <- shiny::renderUI({
      cf <- conflicted()
      if (nrow(cf) == 0L) return(shiny::em("Nothing left to resolve."))
      shiny::radioButtons(
        "conflict_table", sprintf("Conflicted tables (%d)", nrow(cf)),
        choiceNames = sprintf("%s \u2014 %d row(s)", cf$table, cf$n),
        choiceValues = cf$table,
        selected = keep(shiny::isolate(input$conflict_table), cf$table)
      )
    })

    output$conflicts <- DT::renderDT({
      cf <- conflicted()
      src <- merging()
      shiny::req(src)
      if (nrow(cf) == 0L) return(doltlite_pane_conflicts_table(NULL))
      tbl <- keep(input$conflict_table, cf$table)
      detail <- tryCatch(doltlite_pane_conflict_detail(con, tbl),
                         error = function(e) NULL)
      doltlite_pane_conflicts_table(detail, doltlite_pane_pk(con, tbl),
                                    ours = current_branch(), theirs = src)
    })

    resolve_with <- function(side) {
      cf <- shiny::isolate(conflicted())
      if (nrow(cf) == 0L) {
        say("Nothing left to resolve.")
        return()
      }
      tbl <- keep(shiny::isolate(input$conflict_table), cf$table)
      kept <- if (side == "ours") current_branch() else shiny::isolate(merging())
      tryCatch({
        dolt_conflicts_resolve(con, side, tables = tbl)
        left <- nrow(doltlite_pane_conflicted(con))
        say(sprintf(
          "Kept the '%s' version of '%s'. %s", kept, tbl,
          if (left == 0L) "Commit the merge to finish."
          else sprintf("%d table(s) still conflicted.", left)))
      }, error = function(e) {
        say(paste("Could not resolve:", conditionMessage(e)))
      })
      refresh()
    }
    shiny::observeEvent(input$resolve_ours, resolve_with("ours"))
    shiny::observeEvent(input$resolve_theirs, resolve_with("theirs"))

    shiny::observeEvent(input$commit_merge, {
      src <- merging()
      shiny::req(src)
      left <- tryCatch(nrow(dolt_conflicts(con)), error = function(e) 0L)
      if (left > 0L) {
        say(sprintf("%d table(s) still conflicted. Resolve them first.", left))
        return()
      }
      tryCatch({
        doltlite_pane_commit_merge(con, src)
        merging(NULL)
        say(sprintf("Merged '%s'.", src))
      }, error = function(e) {
        say(paste("Could not commit the merge:", conditionMessage(e)))
      })
      refresh()
    })

    # Both ways of throwing away a half-resolved merge ask first.
    confirm <- function(title, id, label) {
      shiny::showModal(shiny::modalDialog(
        "The merge and any choices made in it will be discarded.",
        title = title,
        footer = shiny::tagList(
          shiny::modalButton("Keep resolving"),
          shiny::actionButton(id, label, class = "btn-danger")
        )
      ))
    }

    discard_merge <- function() {
      doltlite_pane_abort_merge(con)
      merging(NULL)
    }

    shiny::observeEvent(input$abort_merge, {
      confirm("Abort this merge?", "confirm_abort", "Abort merge")
    })

    shiny::observeEvent(input$confirm_abort, {
      shiny::removeModal()
      discard_merge()
      say("Merge aborted. Nothing was changed.")
      refresh()
    })

    # Closing the window must not strand an open transaction on the caller's
    # connection, so an unfinished merge is rolled back on the way out.
    session$onSessionEnded(function() {
      if (!is.null(shiny::isolate(merging()))) doltlite_pane_abort_merge(con)
    })

    shiny::observeEvent(input$done, {
      if (is.null(merging())) {
        shiny::stopApp()
      } else {
        confirm("Close and abort the merge?", "confirm_close",
                "Abort and close")
      }
    })

    shiny::observeEvent(input$confirm_close, {
      discard_merge()
      shiny::stopApp()
    })
  }
}
