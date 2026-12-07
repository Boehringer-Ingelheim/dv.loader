DB <- local({
  ROW_NAMES_BACKUP_FIELD <- "__db_row_names__"

  AVAILABLE_CPU_COUNT <- local({
    # use whatever base R thinks is the correct value:
    res <- parallel::detectCores() 
     
    # if cgroups is set up (common for docker containers), use that instead:
    if (file.exists("/sys/fs/cgroup/cpu.max")) {
      # see "cpu.max" on https://docs.kernel.org/admin-guide/cgroup-v2.html
      max_period <- strsplit(readLines("/sys/fs/cgroup/cpu.max", warn = FALSE), " ")[[1]]
      if (max_period[[1]] != "max")  res <- (floor(as.numeric(val[[1]]) / as.numeric(val[[2]])))
    }
   
    # if the environment provides an explicit hint to OpenMP, use that instead:
    omp_num_threads <- as.integer(Sys.getenv("OMP_NUM_THREADS"))
    if (is.finite(omp_num_threads) && omp_num_threads > 0L) res <- omp_num_threads
    
    # ensure we run at least on one core
    res <- max(res, 1L)
    
    return(res)
  })
  
  structure_from_data_frame <- function(df) {
    # discards contents from `df` while maintaining column types, names, labels and other attributes
    res <- df[0, ]
    for (i in seq_along(df)) attributes(res[[i]]) <- attributes(df[[i]])
    attrs <- attributes(df)
    attrs[["row.names"]] <- NULL
    attributes(res) <- attrs
    attr(res, ROW_NAMES_BACKUP_FIELD) <- attr(df, "row.names") # deal with R messing with `row.names` when we drop rows
    return(res)
  }
  
  structure_and_contents_from_data <- function(data) {
    # take arbitrarily nested list (a tree) of datatrames and produce a list with:
    # - a skeleton where all data.frames have been shortened to zero rows while preserving their attributes
    # - a list of the unabridged dataframes as discovered while traversing the tree in preorder
    res_df <- list()
    res_structure <- NULL
    
    if (is.data.frame(data)) {
      for (i_col in seq_len(ncol(data))){
        data_and_summary <- dv.loader::reduce_column_memory_footprint(data[[i_col]])
        data[[i_col]] <- data_and_summary[["data"]]
      }
      res_df <- list(data)
      res_structure <- structure_from_data_frame(data)
    } else if (is.list(data)) {
      for (i in seq_along(data)){
        sub_res <- structure_and_contents_from_data(data[[i]])
        res_df <- c(res_df, sub_res[["df"]])
        data[[i]] <- sub_res[["structure"]]
      }
      res_structure <- data
    } else {
      stop(sprintf("Expected nested list of data.frames, but found unsupported type: %s"), typeof(data))
    }
    
    res <- list(df = res_df, structure = res_structure)
    return(res)
  }
  
  get_dataframe_fnames <- function(count) {
    number_width <- nchar(as.character(count))
    format_string <- paste0("%0", number_width, "d.arrow")
    file_names <- sprintf(format_string, seq_len(count))
    return(file_names)
  }
  
  save_split_data_as_single_tar_file <- function(data, full_destination_path) {
    # takes output from `structure_and_contents_from_data` and serializes it as a .tar file to `full_destination_path`
    stopifnot(setequal(names(data), c("df", "structure")))
    
    folder <- tempfile(pattern = "dir")
    dir.create(folder); on.exit(unlink(folder, recursive = TRUE), add = TRUE, after = FALSE)
    
    # version
    version_path <- file.path(folder, "version.txt")
    writeLines("1", version_path)
    
    # structure 
    structure_path <- file.path(folder, "structure.rds")
    saveRDS(data[["structure"]], structure_path)
    
    # data 
    dfs <- data[["df"]]
    dataframe_fnames <- get_dataframe_fnames(length(dfs))
    df_paths <- file.path(folder, dataframe_fnames)
    
    cat("Writing data bundle:\n")
    pb_max <- length(dfs) + 1 # one for each data.frames; one for the tar step
    pb <- utils::txtProgressBar(min = 0, max = pb_max, style = 3); on.exit(close(pb), add = TRUE, after = FALSE)
   
    # NOTE: we don"t expose this as a parameter because it will be unnecessary when we move to `qdata`
    ASSUMED_CLIENT_CPU_COUNT <- 2L 
    
    for (i in seq_along(dfs)){
      arrow::write_ipc_file(x = dfs[[i]], sink = df_paths[[i]],
                            chunk_size = ceiling(nrow(dfs[[i]]) / ASSUMED_CLIENT_CPU_COUNT),
                            compression = "zstd", compression_level = 0)
      
      utils::setTxtProgressBar(pb, i)
    }
    
    cwd <- setwd(folder); on.exit(setwd(cwd), add = TRUE, after = FALSE)
    
    utils::tar(full_destination_path, c("version.txt", "structure.rds", dataframe_fnames))
    utils::setTxtProgressBar(pb, pb_max)
    
    return(NULL)
  }
  
  data_from_structure_and_contents <- function(folder) {
    restore_attrs <- function(df, df0) {
      for (i in seq_along(df0)) attributes(df[[i]]) <- attributes(df0[[i]])
      attributes(df) <- attributes(df0)
      attr(df, ROW_NAMES_BACKUP_FIELD) <- NULL
      attr(df, "row.names") <- attr(df0, ROW_NAMES_BACKUP_FIELD)
      
      return(df)
    }
    
    attach_df_to_structure <- function(st, in_out) {
      if (is.data.frame(st)) {
        paths <- in_out[["paths"]]; if (length(paths) < 1) stop(sprintf("Ran out of data for structure"))
        path <- paths[[1]]; in_out[["paths"]] <- paths[-1]
        df <- arrow::read_ipc_file(file = path, as_data_frame = TRUE, mmap = TRUE)
        st <- restore_attrs(df, st)
      } else if (is.list(st)) {
        for (i in seq_along(st)) st[[i]] <- attach_df_to_structure(st[[i]], in_out)
      } else {
        stop(sprintf("Unsupported type %s"), typeof(st))
      }
      
      return(st)
    }
    
    fnames <- list.files(folder)
    
    metadata_fnames <- c("version.txt", "structure.rds")
    fname_count <- length(fnames)
    dataframe_count <- max(0L, fname_count - 2L)
    expected_fnames <- c(metadata_fnames, get_dataframe_fnames(dataframe_count))
    stopifnot(setequal(fnames, expected_fnames))
    
    version <- readLines(file.path(folder, "version.txt"))
    stopifnot(version == "1")
    
    structure_path <- file.path(folder, "structure.rds")
    res <- readRDS(structure_path)
    in_out <- new.env(parent = emptyenv())
    in_out[["paths"]] <- file.path(folder, setdiff(fnames, metadata_fnames))
    opts <- options(arrow.use_altrep = FALSE); on.exit(options(opts), add = TRUE, after = FALSE)
    arrow::set_cpu_count(AVAILABLE_CPU_COUNT)
    arrow::set_io_thread_count(AVAILABLE_CPU_COUNT)
    res <- attach_df_to_structure(res, in_out)
    if (length(in_out[["paths"]])) stop(sprintf("Excess data for structure"))
    return(res)
  }
  
  data_from_structure_and_contents_raw <- function(files_raw) {
    restore_attrs <- function(df, df0) {
      for (i in seq_along(df0)) attributes(df[[i]]) <- attributes(df0[[i]])
      attributes(df) <- attributes(df0)
      attr(df, ROW_NAMES_BACKUP_FIELD) <- NULL
      attr(df, "row.names") <- attr(df0, ROW_NAMES_BACKUP_FIELD)
      
      return(df)
    }
    
    attach_raw_df_to_structure <- function(st) {
      if (is.data.frame(st)) {
        if (g_next_file_idx > length(files_raw)) stop(sprintf("Ran out of data for structure"))
        t0 <- Sys.time()
        df <- arrow::read_ipc_file(file = files_raw[[g_next_file_idx]], as_data_frame = TRUE, mmap = TRUE)
        t1 <- Sys.time()
        dataframe_time <<- dataframe_time + (t1 - t0)
        g_next_file_idx <<- g_next_file_idx + 1
        st <- restore_attrs(df, st)
      } else if (is.list(st)) {
        for (i in seq_along(st)) st[[i]] <- attach_raw_df_to_structure(st[[i]])
      } else {
        stop(sprintf("Unsupported type %s"), typeof(st))
      }
      
      return(st)
    }
   
    fnames <- names(files_raw)
    
    metadata_fnames <- c("version.txt", "structure.rds")
    fname_count <- length(fnames)
    dataframe_count <- max(0L, fname_count - 2L)
    expected_fnames <- c(metadata_fnames, get_dataframe_fnames(dataframe_count))
    stopifnot(setequal(fnames, expected_fnames))
   
    t0 <- Sys.time() 
    con <- rawConnection(files_raw[["version.txt"]])
    version <- readLines(con)
    close(con)
    stopifnot(version == "1")
    t1 <- Sys.time()
    message(sprintf("Time spent in version.txt parsing: %.2f\n", t1 - t0))
    
    t0 <- Sys.time() 
    con <- gzcon(rawConnection(files_raw[["structure.rds"]]))
    res <- readRDS(con)
    close(con)
    t1 <- Sys.time()
    message(sprintf("Time spent in structure.rds parsing: %.2f\n", t1 - t0))
    
    files_raw[["version.txt"]] <- NULL
    files_raw[["structure.rds"]] <- NULL
    
    g_next_file_idx <- 1L
    dataframe_time <- 0
    
    opts <- options(arrow.use_altrep = FALSE); on.exit(options(opts), add = TRUE, after = FALSE)
    res <- attach_raw_df_to_structure(res)
    
    message(sprintf("Time spent in dataframe parsing: %.2f\n", dataframe_time))
    
    if (g_next_file_idx < length(files_raw)) stop(sprintf("Excess data for structure"))
    return(res)
  }
  
  guess_storage_kind <- function(s) {
    # "file" is the default; "pin" if `s` contains a single @ sign
    res <- "file"
    one_at_sign_regexp <- "^[^@]*@[^@]*$"
    if (grepl(one_at_sign_regexp, s)) {
      res <- "pin"
      require("pins")
    }
    return(res)
  }
  
  store_data_bundle <- function(data, destination) {
    destination_kind <- guess_storage_kind(destination)
    
    final_destination <- destination 
    if (destination_kind == "pin") {
      destination <- tempfile(pattern = "tmp.tar")
      on.exit(unlink(destination))
    } else {
      stopifnot(destination_kind == "file")
    }
    
    reshaped_data <- structure_and_contents_from_data(data)
    save_split_data_as_single_tar_file(reshaped_data, destination)
    
    if (destination_kind == "pin") {
      board <- pins::board_connect()
      pins::pin_upload(board = board, paths = destination, name = final_destination, metadata = list(version = 1))
    }
    
    NULL
  }
  
  untar_raw <- function(tar_raw) {
    res <- list()
    byte_count <- length(tar_raw)
    
    i_byte <- 1L
    while (i_byte + 511L <= byte_count) {
      header <- tar_raw[i_byte:(i_byte + 511L)]
      if (all(header == 0L)) break
    
      # https://en.wikipedia.org/wiki/Tar_(computing)#Header
      # file name (bytes 1:100)
      raw_name <- header[1:100]
      name <- rawToChar(raw_name[seq_len(match(as.raw(0L), raw_name, nomatch = 101L) - 1L)])
      
      # file octal size (bytes 125:136)
      raw_size <- header[125:135] # 136 is null terminator
      size <- strtoi(rawToChar(raw_size), base = 8L)
      
      # NOTE: Not great. We create a full copy of the (compressed) contents in memory
      data_start <- i_byte + 512L
      res[[name]] <- if (size > 0L) tar_raw[data_start:(data_start + size - 1L)] else raw(0L)
      
      i_byte <- data_start + ((size + 511L) %/% 512L) * 512L
    }
    
    return(res)
  }
  
  load_data_bundle <- function(origin) {
    origin_kind <- guess_storage_kind(origin)
    if (origin_kind == "pin") {
      board <- pins::board_connect()
      origin <- pins::pin_download(board = board, name = origin)
    } else {
      stopifnot(origin_kind == "file")
    }
    
    raw_contents <- readBin(con = origin, what = "raw", n = file.size(origin))
    # NOTE: If we move away from the `.tar` bundle to `.qdata`, we could just check `raw_contents` for a file type signature
    #       and load that with `qs2::qd_deserialize()` to avoid all these memory copies
    t0 <- Sys.time()
    raw_files <- untar_raw(raw_contents)
    t1 <- Sys.time()
    message(sprintf("Time untaring: %.2f\n", t1 - t0))
    data <- data_from_structure_and_contents_raw(raw_files)
    
    return(data)
  }
  
  return(
    list(
      public = list(
        store_data_bundle = store_data_bundle,
        load_data_bundle = load_data_bundle 
      )
    )
  )
})

#" Save data to destination as a single bundle of data
#"
#" @param data data
#" @param destination destination
#" @export
store_data_bundle <- DB[["public"]][["store_data_bundle"]] # TODO: Proper docs

#" Load data from origin
#"
#" @param origin origin
#" @return contents of the bundle
#" @export
load_data_bundle <- DB[["public"]][["load_data_bundle"]] # TODO: Proper docs

# TODO: Remove
run_local_example <- FALSE
if (run_local_example) {
  df <- cars
  attr(df, "label") <- "Classic `cars` dataset"
  attr(df[["speed"]], "label") <- "Speed (mph)"
  attr(df[["dist"]], "label") <- "Stopping distance (ft)"
  
  data_orig <- list(cars1 = df, cars2 = df, cars3 = list(cars31 = df, cars32 = df))
  unlink("/tmp/data_tree", recursive = TRUE)
  dir.create("/tmp/data_tree")
  
  #path <- "/tmp/data_tree/file.tar" #nolint
  path <- "user_name@connect_server.domain/cars_example"
  
  store_data_bundle(data_orig, path)
  data_loaded <- load_data_bundle(path)
  print("Data loaded")
}
