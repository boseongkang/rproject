# Part 2: build one row per household from the 2017 Complete Journey data.
# Features use only purchases from Jan 1 to Sep 30 (feature period).
# The outcome uses only purchases from Oct 1 to Dec 31 (holdout period).

library(completejourney)
library(tidyverse)
library(lubridate)

dir.create("data", showWarnings = FALSE)
dir.create("output", showWarnings = FALSE)

feature_start <- as_date("2017-01-01")
feature_end <- as_date("2017-09-30")
holdout_start <- as_date("2017-10-01")
holdout_end <- as_date("2017-12-31")

# Full transaction table. get_transactions() downloads it from the package's
# GitHub repository, so the result is cached in data/.
transactions_file <- "data/transactions_full.rds"
if (file.exists(transactions_file)) {
  transactions <- readRDS(transactions_file)
} else {
  transactions <- get_transactions()
  saveRDS(transactions, transactions_file, compress = "xz")
}

# The time zone is read from the timestamps themselves. Dates are taken in
# that zone, so the split into periods does not depend on the time zone
# setting of the computer that runs the code.
data_tz <- attr(transactions$transaction_timestamp, "tzone")[1]
stopifnot(is.character(data_tz), nzchar(data_tz))

transactions <- transactions |>
  mutate(purchase_date = as_date(transaction_timestamp, tz = data_tz))

# Data checks shown in the report
data_checks <- tibble(
  rows = nrow(transactions),
  households = n_distinct(transactions$household_id),
  first_date = min(transactions$purchase_date),
  last_date = max(transactions$purchase_date),
  rows_after_2017 = sum(transactions$purchase_date > holdout_end),
  rows_nonpositive_sales = sum(transactions$sales_value <= 0),
  rows_nonpositive_quantity = sum(transactions$quantity <= 0)
)

# Keep purchases with a positive sale and quantity inside 2017
purchases <- transactions |>
  filter(purchase_date >= feature_start, purchase_date <= holdout_end,
         sales_value > 0, quantity > 0) |>
  left_join(products |> select(product_id, manufacturer_id, department, brand,
                               product_category),
            by = "product_id")

feature_purchases <- purchases |> filter(purchase_date <= feature_end)
holdout_purchases <- purchases |> filter(purchase_date >= holdout_start)

# Does the filter matter? Sales value held by the removed rows, and whether
# counting every row would change which households are active in each period.
removed_rows <- transactions$sales_value <= 0 | transactions$quantity <= 0
active_all_rows <- unique(transactions$household_id[transactions$purchase_date <= feature_end])
returned_all_rows <- intersect(
  active_all_rows,
  transactions$household_id[transactions$purchase_date >= holdout_start]
)
filter_check <- tibble(
  rows_removed = sum(removed_rows),
  sales_value_removed = round(sum(transactions$sales_value[removed_rows]), 2),
  sales_value_total = round(sum(transactions$sales_value), 2),
  same_households = setequal(active_all_rows, unique(feature_purchases$household_id)),
  same_returned = setequal(returned_all_rows,
                           intersect(feature_purchases$household_id, holdout_purchases$household_id))
)

# Quantity is not comparable across departments: fuel rows record a volume,
# not a number of items. Quantity is therefore not summed into a feature.
quantity_check <- feature_purchases |>
  mutate(department_group = if_else(!is.na(department) & department == "FUEL",
                                    "Fuel", "All other departments")) |>
  group_by(department_group) |>
  summarise(rows = n(), median_quantity = median(quantity), .groups = "drop")

# Product roll up: share of sales value in the largest departments
top_departments <- feature_purchases |>
  filter(!is.na(department)) |>
  group_by(department) |>
  summarise(spend = sum(sales_value), .groups = "drop") |>
  slice_max(spend, n = 6) |>
  pull(department)

department_totals <- feature_purchases |>
  mutate(dept_group = if_else(department %in% top_departments, department, "OTHER")) |>
  group_by(dept_group) |>
  summarise(sales_value = sum(sales_value), .groups = "drop") |>
  mutate(share = sales_value / sum(sales_value)) |>
  arrange(desc(share))

department_shares <- feature_purchases |>
  mutate(dept_group = if_else(department %in% top_departments, department, "OTHER")) |>
  group_by(household_id, dept_group) |>
  summarise(spend = sum(sales_value), .groups = "drop") |>
  group_by(household_id) |>
  mutate(share = spend / sum(spend)) |>
  ungroup() |>
  mutate(dept_group = paste0("share_",
                             str_to_lower(str_replace_all(dept_group, "[^A-Za-z]+", "_")))) |>
  select(household_id, dept_group, share) |>
  pivot_wider(names_from = dept_group, values_from = share, values_fill = 0)

# Behavioral features (feature period only)
behavior <- feature_purchases |>
  group_by(household_id) |>
  summarise(
    recency = as.numeric(feature_end - max(purchase_date)),
    tenure = as.numeric(feature_end - min(purchase_date)),
    frequency = n_distinct(basket_id),
    active_weeks = n_distinct(week),
    monetary = sum(sales_value),
    avg_basket = monetary / frequency,
    product_diversity = n_distinct(product_id),
    category_count = n_distinct(product_category, na.rm = TRUE),
    department_count = n_distinct(department, na.rm = TRUE),
    store_count = n_distinct(store_id),
    # A purchase line is one product in one basket
    promo_item_share = mean(retail_disc != 0),
    coupon_item_share = mean(coupon_disc != 0),
    # Share of the shelf price the household did not pay. In this package the
    # discounts are positive numbers: the shelf price is the sales value plus
    # the loyalty card discount and the coupon match, and the household's
    # savings are those two plus the manufacturer coupon.
    discount_share = sum(retail_disc + coupon_match_disc + coupon_disc) /
      sum(sales_value + retail_disc + coupon_match_disc),
    private_label_share = sum(sales_value[brand == "Private"], na.rm = TRUE) / monetary,
    # Spending trend inside the feature period: monthly pace in Jul to Sep
    # divided by the monthly pace in Jan to Jun (below 1 = slowing down)
    h1_spend = sum(sales_value[purchase_date < as_date("2017-07-01")]),
    q3_spend = monetary - h1_spend,
    .groups = "drop"
  ) |>
  mutate(spend_trend = if_else(h1_spend > 0, (q3_spend / 3) / (h1_spend / 6), NA_real_))

# Campaigns that started by the end of the feature period
campaigns_received <- campaigns |>
  inner_join(campaign_descriptions, by = "campaign_id") |>
  filter(start_date <= feature_end) |>
  count(household_id, name = "campaigns_received")

# Outcome: at least one purchase in the holdout period
returned <- holdout_purchases |>
  group_by(household_id) |>
  summarise(holdout_spend = sum(sales_value), .groups = "drop") |>
  mutate(retained = 1L)

customers <- behavior |>
  left_join(department_shares, by = "household_id") |>
  left_join(campaigns_received, by = "household_id") |>
  left_join(demographics, by = "household_id") |>
  left_join(returned, by = "household_id") |>
  mutate(
    campaigns_received = replace_na(campaigns_received, 0L),
    retained = replace_na(retained, 0L),
    # holdout_spend is used only to check segment value, never as a model input
    holdout_spend = replace_na(holdout_spend, 0),
    has_demographics = !is.na(household_size),
    family_size = parse_number(as.character(household_size))
  )

# What would the outcome look like with transactions_sample, the sample of
# rows that ships with the package? Same definitions, sample rows only.
sample_households <- transactions_sample |>
  mutate(purchase_date = as_date(transaction_timestamp, tz = data_tz)) |>
  filter(sales_value > 0, quantity > 0) |>
  group_by(household_id) |>
  summarise(in_feature = any(purchase_date <= feature_end),
            in_holdout = any(purchase_date >= holdout_start & purchase_date <= holdout_end),
            .groups = "drop") |>
  filter(in_feature) |>
  left_join(customers |> select(household_id, retained), by = "household_id")

sample_check <- tibble(
  sample_rows = nrow(transactions_sample),
  full_rows = nrow(transactions),
  households_in_sample = nrow(sample_households),
  return_rate_in_sample = mean(sample_households$in_holdout),
  look_lost_in_sample = sum(!sample_households$in_holdout),
  of_these_returned_in_full_data = sum(!sample_households$in_holdout &
                                         sample_households$retained == 1, na.rm = TRUE)
)

saveRDS(customers, "data/customers.rds", compress = "xz")
write_csv(data_checks, "output/data_checks.csv")
write_csv(filter_check, "output/filter_check.csv")
write_csv(sample_check, "output/sample_check.csv")
