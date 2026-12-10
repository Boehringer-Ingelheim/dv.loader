test_that("encoding and decoding of bundled collections of data" |> vdoc[["add_spec"]](specs$bundle), {
  
  data_in <- list(
    mtcars = datasets::mtcars,
    iris = datasets::iris,
    nested = list(
      airquality = datasets::airquality
    )
  )
  attr(data_in[["mtcars"]][["cyl"]], "label") <- "Cylinders"
  attr(data_in[["iris"]], "label") <- "Edgar Anderson's Iris Data"
  
  bundle_fname <- tempfile('data', fileext = '.bundle'); on.exit(rm(bundle_fname), add = TRUE, after = FALSE)
  dv.loader::store_data_bundle(data = data_in, destination = bundle_fname, reduce_memory_footprint = FALSE)
  data_out <- dv.loader::load_data_bundle(bundle_fname)
  expect_identical(data_in, data_out)
})
