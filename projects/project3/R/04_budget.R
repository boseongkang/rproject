# Part 7: evidence for the budget and the $1,000,000 allocation.
# Requires `customers` with segments (R/02) and predicted_return (R/03).

library(tidyverse)

budget_total <- 1000000

# Campaign exposure over the whole data set: every campaign in the data,
# including the ones that started during the holdout period. This is used only to describe
# who returned with and without campaigns. It is never a model input (the
# model uses campaigns_received, which stops at September 30).
campaigns_all <- campaigns |>
  count(household_id, name = "campaigns_all")
n_campaigns <- n_distinct(campaigns$campaign_id)

customers_campaigns <- customers |>
  left_join(campaigns_all, by = "household_id") |>
  mutate(campaigns_all = replace_na(campaigns_all, 0L),
         campaign = if_else(campaigns_all > 0, "At least one campaign", "No campaign"))

# Evidence by segment
segment_value <- customers_campaigns |>
  group_by(segment) |>
  summarise(
    households = n(),
    total_spend = sum(monetary),
    holdout_spend = sum(holdout_spend),
    median_products = median(product_diversity),
    promo_share = mean(promo_item_share),
    coupon_share = mean(coupon_item_share),
    campaigns_mean = mean(campaigns_all),
    return_rate = mean(retained),
    predicted_return = mean(predicted_return),
    .groups = "drop"
  ) |>
  mutate(
    household_pct = households / sum(households),
    spend_pct = total_spend / sum(total_spend),
    holdout_spend_pct = holdout_spend / sum(holdout_spend),
    equal_budget_pct = 1 / n()
  )

# Return rate by whether the household received any campaign at all
campaign_check <- customers_campaigns |>
  group_by(segment, campaign) |>
  summarise(households = n(), return_rate = mean(retained), .groups = "drop")

# Difference in return rate (with a campaign minus without) inside each segment
campaign_gap <- campaign_check |>
  pivot_wider(names_from = campaign, values_from = c(households, return_rate)) |>
  transmute(segment,
            households_none = `households_No campaign`,
            households_some = `households_At least one campaign`,
            gap_points = 100 * (`return_rate_At least one campaign` - `return_rate_No campaign`))

# How the predicted probabilities are used inside each segment: households
# below the cutoff chosen in Part 6 are flagged as at risk and contacted first.
risk_by_segment <- customers |>
  group_by(segment) |>
  summarise(
    households = n(),
    flagged = sum(predicted_return < chosen_cutoff),
    flagged_pct = mean(predicted_return < chosen_cutoff),
    did_not_return = sum(retained == 0),
    did_not_return_flagged = sum(retained == 0 & predicted_return < chosen_cutoff),
    .groups = "drop"
  )

# Did Valuable but slipping households recover from October to December only
# because of the retailer's own campaigns? Split them by whether they were
# included in a campaign that ran during those months. Paces are relative to
# the household's own Jan to Sep pace. A check only, never a model input.
campaigns_in_holdout <- campaigns |>
  inner_join(campaign_descriptions, by = "campaign_id") |>
  filter(start_date <= holdout_end, end_date >= holdout_start) |>
  distinct(household_id) |>
  mutate(campaign_in_holdout = TRUE)

slipping_recovery <- customers |>
  filter(segment == "Valuable but slipping") |>
  left_join(campaigns_in_holdout, by = "household_id") |>
  mutate(campaign_in_holdout = replace_na(campaign_in_holdout, FALSE)) |>
  group_by(campaign_in_holdout) |>
  summarise(households = n(),
            q3_pace = median((q3_spend / 3) / (monetary / 9)),
            holdout_pace = median(holdout_spend / (monetary / 3)),
            .groups = "drop")

# Spending changes from one quarter to the next with no action from this plan.
# Total spending in Oct to Dec relative to Jul to Sep (both are three months)
# and to the Jan to Sep three month average, by segment. This shows why a
# before and after comparison cannot measure a campaign. A check only.
segment_rebound <- customers |>
  group_by(segment) |>
  summarise(households = n(),
            q3_total = sum(q3_spend),
            q4_total = sum(holdout_spend),
            q4_over_q3 = q4_total / q3_total,
            q4_over_jan_sep = q4_total / (sum(monetary) / 3),
            # spending per household per quarter: Jan to Jun pace, then Jul to Sep
            h1_per_quarter = sum(h1_spend) / 2 / n(),
            q3_per_household = sum(q3_spend) / n(),
            .groups = "drop") |>
  mutate(q3_change = q3_per_household - h1_per_quarter)

# Does the risk flag separate leavers inside a segment? All households, and
# the test households alone (the model was not fitted on them).
flag_check <- customers |>
  mutate(flagged = predicted_return < chosen_cutoff,
         in_test = household_id %in% test_ids) |>
  group_by(segment, flagged) |>
  summarise(households = n(),
            left = sum(retained == 0),
            left_rate = mean(retained == 0),
            test_households = sum(in_test),
            test_left = sum(in_test & retained == 0),
            .groups = "drop") |>
  mutate(test_left_rate = test_left / test_households)

# Why the plan aims at spending and not at the return rate (Strategy section).
# Households are ranked by their January to September spending and cut into
# ten groups of equal size (group 1 spent the most). A description only.
value_groups <- customers |>
  mutate(spend_group = ntile(desc(monetary), 10)) |>
  group_by(spend_group) |>
  summarise(households = n(),
            spend = sum(monetary),
            holdout_total = sum(holdout_spend),
            did_not_return = sum(retained == 0),
            .groups = "drop") |>
  mutate(spend_pct = spend / sum(spend),
         holdout_spend_pct = holdout_total / sum(holdout_total),
         did_not_return_pct = did_not_return / sum(did_not_return))

# How much spending is at stake when a household does not return, and how
# much when a household returns but spends less. A household's pace is its
# own January to September spending divided by three (nine months to three).
is_lost <- customers$retained == 0
is_slipping_back <- customers$segment == "Valuable but slipping" & customers$retained == 1

return_stakes <- tibble(
  did_not_return = sum(is_lost),
  spend_pct_not_returned = sum(customers$monetary[is_lost]) / sum(customers$monetary),
  pace_not_returned = sum(customers$monetary[is_lost]) / 3,
  holdout_total = sum(customers$holdout_spend),
  slipping_returned = sum(is_slipping_back),
  slipping_returned_pace = sum(customers$monetary[is_slipping_back]) / 3,
  slipping_returned_holdout = sum(customers$holdout_spend[is_slipping_back])
) |>
  mutate(pace_not_returned_pct = pace_not_returned / holdout_total,
         slipping_returned_shortfall = slipping_returned_pace - slipping_returned_holdout,
         shortfall_over_pace_not_returned = slipping_returned_shortfall / pace_not_returned)

# Allocation (strategy: maximize long term customer value)
allocation <- tribble(
  ~segment, ~allocation, ~action,
  "VIP loyal", 250000,
  "Recognition and relevant offers in categories they already buy; no broad discounts",
  "Growth regulars", 450000,
  "Cross selling into categories they do not buy yet, with targeted incentives",
  "Valuable but slipping", 250000,
  "Targeted win back offers based on what they bought before",
  "Low engagement", 50000,
  "Low cost automated reminders and seasonal campaigns only"
) |>
  mutate(segment = factor(segment, levels = levels(customers$segment)),
         percent = allocation / budget_total)

stopifnot(sum(allocation$allocation) == budget_total)

budget_table <- allocation |>
  left_join(segment_value |>
              select(segment, households, household_pct, predicted_return, return_rate, spend_pct),
            by = "segment") |>
  # budget per household relative to an equal amount per household (1 = equal)
  mutate(budget_index = percent / household_pct)

# Assumptions 1 and 2 in numbers. Each segment's budget is compared with what
# the segment spent in all of 2017 (January to December). The holdout months
# are part of that year; they are used here as a description, never as a
# model input.
year_spend_total <- sum(customers$monetary + customers$holdout_spend)

budget_vs_spend <- budget_table |>
  select(segment, households, allocation) |>
  left_join(customers |>
              group_by(segment) |>
              summarise(year_spend = sum(monetary + holdout_spend), .groups = "drop"),
            by = "segment") |>
  mutate(budget_per_household = allocation / households,
         year_spend_per_household = year_spend / households,
         budget_share_of_year_spend = allocation / year_spend,
         # the same two measures relative to VIP loyal (1 = the same as VIP loyal)
         per_dollar_vs_vip = budget_share_of_year_spend /
           budget_share_of_year_spend[segment == "VIP loyal"],
         per_household_vs_vip = budget_per_household /
           budget_per_household[segment == "VIP loyal"])

# The same comparison if the households in the data stand for a customer base
# 10, 100, or 1,000 times as large, with the same mix of segments and the
# same spending per household. The sizes are reference points only: the data
# do not give the retailer's real size.
scale_check <- map_dfr(c(1, 10, 100, 1000), \(m) {
  budget_vs_spend |>
    transmute(segment,
              base_multiple = m,
              base_households = m * nrow(customers),
              budget_per_household = budget_per_household / m,
              budget_share_of_year_spend = budget_share_of_year_spend / m)
})

# One row per household with its cluster, segment, and predicted probability
household_segments <- customers |>
  mutate(flagged_at_risk = predicted_return < chosen_cutoff,
         predicted_return = round(predicted_return, 4)) |>
  select(household_id, cluster, segment, predicted_return, flagged_at_risk, retained)

write_csv(segment_value, "output/segment_value.csv")
write_csv(campaign_check, "output/campaign_check.csv")
write_csv(risk_by_segment, "output/risk_by_segment.csv")
write_csv(slipping_recovery, "output/slipping_recovery.csv")
write_csv(segment_rebound, "output/segment_rebound.csv")
write_csv(flag_check, "output/flag_check.csv")
write_csv(value_groups, "output/value_groups.csv")
write_csv(return_stakes, "output/return_stakes.csv")
write_csv(budget_table, "output/budget_table.csv")
write_csv(budget_vs_spend, "output/budget_vs_spend.csv")
write_csv(scale_check, "output/scale_check.csv")
write_csv(household_segments, "output/household_segments.csv")
