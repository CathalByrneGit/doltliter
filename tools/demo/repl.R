# The R session behind the demo page. It reads code from stdin up to a line
# holding only \004, runs it, and ends the output with a \036 (RS) line that
# says how it went. State is kept from one run to the next.
options(width = 76, digits = 7, warn = 1, crayon.enabled = FALSE)
suppressPackageStartupMessages(library(doltliter))
local({
  input <- file("stdin", "r")
  done <- function(status) { cat("\n\036", status, "\n", sep = ""); flush(stdout()) }
  done("ready")
  repeat {
    code <- character()
    repeat {
      line <- readLines(input, n = 1L, warn = FALSE)
      if (!length(line)) quit("no")
      if (identical(line, "\004")) break
      code <- c(code, line)
    }
    status <- tryCatch({
      withCallingHandlers({
        for (e in parse(text = code, keep.source = FALSE, encoding = "UTF-8")) {
          r <- withVisible(eval(e, globalenv()))
          if (r$visible) print(r$value)
        }
      }, warning = function(w) {
        cat("Warning: ", conditionMessage(w), "\n", sep = "")
        invokeRestart("muffleWarning")
      }, message = function(m) {
        cat(conditionMessage(m))
        invokeRestart("muffleMessage")
      })
      "ok"
    }, error = function(e) {
      cat("Error: ", conditionMessage(e), "\n", sep = "")
      "error"
    })
    done(status)
  }
})
