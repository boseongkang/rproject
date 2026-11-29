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

# Full transactions (1,469,307 rows). get_transactions() downloads them from
# the package's GitHub repository, so the result is cached in data/.
transactions_file <- "data/transactions_full.rds"
if (file.exists(transactions_file)) {
  transactions <- readRDS(transactions_file)
} else {
  transactions <- get_transactions()
  saveRDS(transactions, transactions_file, compress = "xz")
}

transactions <- transactions |>
  mutate(purchase_date = as_date(transaction_timestamp))

# Data checks reported in the report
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

# Product roll up: share of spending in the largest departments
top_departments <- feature_purchases |>
  filter(!is.na(department)) |>
  group_by(department) |>
  summarise(spend = sum(sales_value), .groups = "drop") |>
  slice_max(spend, n = 6) |>
  pull(department)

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
    items = sum(quantity),
    product_diversity = n_distinct(product_id),
    category_count = n_distinct(product_category, na.rm = TRUE),
    department_count = n_distinct(department, na.rm = TRUE),
    store_count = n_distinct(store_id),
    promo_item_share = mean(retail_disc != 0),
    coupon_item_share = mean(coupon_disc != 0),
    discount_share = sum(abs(retail_disc) + abs(coupon_disc)) /
      (monetary + sum(abs(retail_disc) + abs(coupon_disc))),
    private_label_share = sum(sales_value[brand == "Private"], na.rm = TRUE) / monetary,
    .groups = "drop"
  )

# Campaigns that started by the end of the feature period
campaigns_received <- campaigns |>
  inner_join(campaign_descriptions, by = "campaign_id") |>
  filter(start_date <= feature_end) |>
  count(household_id, name = "campaigns_received")

# Outcome: at least one purchase in the holdout period
returned <- holdout_purchases |>
  distinct(household_id) |>
  mutate(retained = 1L)

customers <- behavior |>
  left_join(department_shares, by = "household_id") |>
  left_join(campaigns_received, by = "household_id") |>
  left_join(demographics, by = "household_id") |>
  left_join(returned, by = "household_id") |>
  mutate(
    campaigns_received = replace_na(campaigns_received, 0L),
    retained = replace_na(retained, 0L),
    has_demographics = !is.na(household_size),
    family_size = parse_number(as.character(household_size))
  )

saveRDS(customers, "data/customers.rds", compress = "xz")
write_csv(data_checks, "output/data_checks.csv")
