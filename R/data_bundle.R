DB <- local({
  ROW_NAMES_BACKUP_FIELD <- '__db_row_names__'
  
  structure_from_data_frame <- function(df) {
    # discards contents from `df` while maintaining column types, names, labels and other attributes
    res <- df[0,]
    for (i in seq_along(df)) attributes(res[[i]]) <- attributes(df[[i]])
    attrs <- attributes(df)
    attrs[["row.names"]] <- NULL
    attributes(res) <- attrs
    attr(res, ROW_NAMES_BACKUP_FIELD) <- attr(df, 'row.names') # deal with R messing with `row.names` when we drop rows
    return(res)
  }
  
  structure_and_contents_from_data <- function(data){
    # take arbitrarily nested list (a tree) of datatrames and produce a list with:
    # - a skeleton where all data.frames have been shortened to zero rows while preserving their attributes
    # - a list of the unabridged dataframes as discovered while traversing the tree in preorder
    res_df <- list()
    res_structure <- NULL
    
    if(is.data.frame(data)){
      res_df <- list(data)
      res_structure <- structure_from_data_frame(data)
    } else if(is.list(data)){
      for(i in seq_along(data)){
        sub_res <- structure_and_contents_from_data(data[[i]])
        res_df <- c(res_df, sub_res[["df"]])
        data[[i]] <- sub_res[['structure']]
      }
      res_structure <- data
    } else {
      stop(sprintf('Expected nested list of data.frames, but found unsupported type: %s'), typeof(data))
    }
    
    res <- list(df = res_df, structure = res_structure)
    return(res)
  }
  
  get_parquet_fnames <- function(count){
    number_width <- nchar(as.character(count))
    format_string <- paste0('%0', number_width, 'd.parquet')
    file_names <- sprintf(format_string, seq_len(count))
    return(file_names)
  }
  
  save_split_data_as_single_tar_file <- function(data, full_destination_path){
    # takes output from `structure_and_contents_from_data` and serializes it as a .tar file to `full_destination_path`
    stopifnot(setequal(names(data), c('df', 'structure')))
    
    folder <- tempfile(pattern = 'dir')
    dir.create(folder); on.exit(unlink(folder, recursive = TRUE), add = TRUE, after = FALSE)
    
    # version
    version_path <- file.path(folder, 'version.txt')
    writeLines('1', version_path)
    
    # structure 
    structure_path <- file.path(folder, 'structure.rds')
    saveRDS(data[["structure"]], structure_path)
    
    # data 
    dfs <- data[["df"]]
    df_paths <- file.path(folder, get_parquet_fnames(length(dfs)))
    
    cat('Writing data bundle:\n')
    pb_max <- length(dfs) + 1 # data.frames + tar 
    pb <- utils::txtProgressBar(min = 0, max = pb_max, style = 3); on.exit(close(pb), add = TRUE, after = FALSE)
    
    for(i in seq_along(dfs)){
      arrow::write_parquet(x = dfs[[i]], sink = df_paths[[i]], compression = "lz4", compression_level = 9)
      utils::setTxtProgressBar(pb, i)
    }
    
    cwd <- setwd(folder); on.exit(setwd(cwd), add = TRUE, after = FALSE)
    
    utils::tar(full_destination_path, ".")
    utils::setTxtProgressBar(pb, pb_max)
    
    return(NULL)
  }
  
  data_from_structure_and_contents <- function(folder){
    restore_attrs <- function(df, df0) {
      for (i in seq_along(df0)) attributes(df[[i]]) <- attributes(df0[[i]])
      attributes(df) <- attributes(df0)
      attr(df, ROW_NAMES_BACKUP_FIELD) <- NULL
      attr(df, 'row.names') <- attr(df0, ROW_NAMES_BACKUP_FIELD)
      
      return(df)
    }
    
    attach_df_to_structure <- function(st, in_out){
      if(is.data.frame(st)){
        paths <- in_out[['paths']]; if(length(paths) < 1) stop(sprintf('Ran out of data for structure'))
        path <- paths[[1]]; in_out[['paths']] <- paths[-1]
        df <- arrow::read_parquet(path)
        st <- restore_attrs(df, st)
      } else if(is.list(st)){
        for(i in seq_along(st)) st[[i]] <- attach_df_to_structure(st[[i]], in_out)
      } else {
        stop(sprintf('Unsupported type %s'), typeof(st))
      }
      
      return(st)
    }
    
    fnames <- list.files(folder)
    
    
    metadata_fnames <- c('version.txt', 'structure.rds')
    fname_count <- length(fnames)
    parquet_count <- max(0L, fname_count-2L)
    expected_fnames <- c(metadata_fnames, get_parquet_fnames(parquet_count))
    stopifnot(setequal(fnames, expected_fnames))
    
    version <- readLines(file.path(folder, 'version.txt'))
    stopifnot(version == '1')
    
    structure_path <- file.path(folder, 'structure.rds')
    res <- readRDS(structure_path)
    in_out <- new.env(parent = emptyenv())
    in_out[['paths']] <- file.path(folder, setdiff(fnames, metadata_fnames))
    opts <- options(arrow.use_altrep = FALSE); on.exit(options(opts), add = TRUE, after = FALSE)
    res <- attach_df_to_structure(res, in_out)
    if(length(in_out[['paths']])) stop(sprintf('Excess data for structure'))
    return(res)
  }
  
  guess_storage_kind <- function(s){
    # 'file' is the default; 'pin' if `s` contains a single @ sign
    res <- 'file'
    one_at_sign_regexp <- '^[^@]*@[^@]*$'
    if(grepl(one_at_sign_regexp, s)){
      res <- 'pin'
      require('pins')
    }
    return(res)
  }
  
  store_data_bundle <- function(data, destination){
    destination_kind <- guess_storage_kind(destination)
    
    final_destination <- destination 
    if(destination_kind == 'pin'){
      destination <- tempfile(pattern = 'tmp.tar')
      on.exit(unlink(destination))
    } else {
      stopifnot(destination_kind == 'file')
    }
    
    reshaped_data <- structure_and_contents_from_data(data)
    save_split_data_as_single_tar_file(reshaped_data, destination)
    
    if(destination_kind == 'pin'){
      board <- pins::board_connect()
      pins::pin_upload(board = board, paths = destination, name = final_destination)
    }
    
    NULL
  }
  
  load_data_bundle <- function(origin){
    origin_kind <- guess_storage_kind(origin)
    if(origin_kind == 'pin'){
      board <- pins::board_connect() # TODO: Ideally you'd want a RAM-backed location (cache = '/dev/shm/whatever')
      origin <- pins::pin_download(board = board, name = origin)
    } else {
      stopifnot(destination_kind == 'file')
    }
   
    if(FALSE) { # TODO: Remove. Docker containers restrict the size under /dev/shm to 64 MB
      tmpdir <- '/dev/shm'
    }
    tmpdir <- tempdir() # TODO: Use {archive} or parse .tar/.cpio manually
    
    folder <- tempfile(pattern = 'dir', tmpdir = tmpdir)
    on.exit(unlink(folder), add = TRUE, after = FALSE)
    utils::untar(origin, exdir = folder)
    data <- data_from_structure_and_contents(folder)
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

if(FALSE){ # NOTE: original example of use # TODO: Remove
  if(!exists('dataset_list')){
    board <- pins::board_connect(cache = '/dev/shm/pins')
    t0 <- Sys.time()
    dataset_list <- pins::pin_read(board, 'isabel.glauss@boehringer-ingelheim.com/dataset_list')
    t1 <- Sys.time() # 31.62 seconds
    message(sprintf('Read data in %.2f seconds', t1-t0))
    dataset_list <- setNames(list(dataset_list), '1378-P02/stable/SDTM')
  }
  
  reshaped_data <- structure_and_contents_from_data(dataset_list)
  pin_content_path <- tempfile(fileext = '.tar')
  save_split_data_as_single_tar_file(reshaped_data, pin_content_path)
  pins::pin_upload(board, paths = pin_content_path, name = '1378-0020-parquet')
  unlink(pin_content_path)
  
  t0 <- Sys.time()
  tar_path <- pins::pin_download(board, 'miguel.lechon.ext@boehringer-ingelheim.com/1378-0020-parquet')
  t1 <- Sys.time()
  message(sprintf('Read data in %.2f seconds', t1-t0)) # 120 MB downloaded in 0.48 seconds
  
  folder <- tempfile(pattern = 'dir', tmpdir = '/dev/shm')
  t0 <- Sys.time()
  utils::untar(tar_path, exdir = folder)
  t1 <- Sys.time()
  message(sprintf('Untar took %.2f seconds', t1-t0)) # 0.08 seconds
  
  unlink(tar_path) # recovers memory of original .tar file sitting in memory
  
  times <- numeric(0)
  for(i in seq_len(30)){
    print(i)
    t0 <- Sys.time()
    data <- data_from_structure_and_contents(folder)
    t1 <- Sys.time()
    message(sprintf('Loaded parquet files in %.2f seconds', t1-t0)) # 8.24 seconds (slower sometimes, depending on load)
    times <- c(times, t1-t0)
  }
  print(mean(times))
  
  unlink(folder, recursive = TRUE) # TODO: on.exit
}

#' Save data to destination as a single bundle of data
#'
#' @param data data
#' @param destination destination
#' @export
store_data_bundle <- DB[["public"]][["store_data_bundle"]] # TODO: Proper docs

#' Load data from origin
#'
#' @param origin origin
#' @return contents of the bundle
#' @export
load_data_bundle <- DB[["public"]][["load_data_bundle"]] # TODO: Proper docs

run_local_example <- FALSE
if(run_local_example){
  df <- cars
  attr(df, 'label') <- "Classic `cars` dataset"
  attr(df[['speed']], 'label') <- "Speed (mph)"
  attr(df[['dist']], 'label') <- "Stopping distance (ft)"
  
  data_orig <- list(cars1 = df, cars2 = df, cars3 = list(cars31 = df, cars32 = df))
  unlink('/tmp/data_tree', recursive = T)
  dir.create('/tmp/data_tree')
  
  #path <- '/tmp/data_tree/file.tar'
  path <- 'miguel.lechon.ext@boehringer-ingelheim.com/cars_example'
  
  store_data_bundle(data_orig, path)
  data_loaded <- load_data_bundle(path)
  stopifnot(identical(data_orig, data_loaded))
  print('Data loaded and compared')
}
