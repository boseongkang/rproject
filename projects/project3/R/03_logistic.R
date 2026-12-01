# Part 6: logistic regression for returning in the holdout period.
# Requires `customers` (with PC scores, clusters, and segments) from R/02.
# Follows the class approach: glm(), a score_model() helper, and a sweep of
# probability cutoffs.

library(tidyverse)
library(broom)

# Model variables. Spend trend is missing for households with no spending in
# Jan to Jun (they started in Jul to Sep); they get 1 (no change) and a flag.
# The trend is capped at 3 so a few households with tiny early spending do not
# dominate the coefficient.
model_data <- customers |>
  mutate(
    log_recency = log1p(recency),
    log_frequency = log(frequency),
    log_monetary = log(monetary),
    new_in_q3 = as.integer(is.na(spend_trend)),
    trend = pmin(replace_na(spend_trend, 1), 3),
    cluster = factor(cluster),
    # Shares in percentage points so each odds ratio is per 1 point; on the
    # 0 to 1 scale an odds ratio is per 100 points, far outside the data.
    across(c(promo_item_share, coupon_item_share, private_label_share, share_fuel),
           \(x) 100 * x)
  )

# Stratified 70/30 split so the training and test sets keep the same share of
# households that did not return.
set.seed(167)
test_ids <- model_data |>
  group_by(retained) |>
  slice_sample(prop = 0.30) |>
  ungroup() |>
  pull(household_id)

train_data <- model_data |> filter(!household_id %in% test_ids)
test_data <- model_data |> filter(household_id %in% test_ids)

# Models
base_formula <- retained ~ log_recency + log_frequency + log_monetary + trend +
  new_in_q3 + promo_item_share + coupon_item_share + private_label_share +
  share_fuel + campaigns_received

model_formulas <- list(
  "Base (behavior variables)" = base_formula,
  "PCA scores only (PC1 to PC5)" = retained ~ PC1 + PC2 + PC3 + PC4 + PC5,
  "Base + cluster" = update(base_formula, . ~ . + cluster),
  "Base + PC1 and PC2" = update(base_formula, . ~ . + PC1 + PC2)
)

fitted_models <- map(model_formulas, \(f) glm(f, data = train_data, family = binomial))
base_model <- fitted_models[["Base (behavior variables)"]]

score_model <- function(model, data, cutoff = 0.50) {
  data |>
    mutate(
      predicted_probability = predict(model, newdata = data, type = "response"),
      predicted_class = as.integer(predicted_probability >= cutoff)
    )
}

# ROC AUC from ranks (probability that a random returner is scored above a
# random non returner)
compute_auc <- function(prob, actual) {
  if (length(unique(actual)) < 2) return(NA_real_)
  r <- rank(prob)
  n1 <- sum(actual == 1)
  n0 <- sum(actual == 0)
  (sum(r[actual == 1]) - n1 * (n1 + 1) / 2) / (n1 * n0)
}

safe_div <- function(a, b) if (b == 0) NA_real_ else a / b

class_metrics <- function(actual, predicted) {
  tp <- sum(predicted == 1 & actual == 1)
  tn <- sum(predicted == 0 & actual == 0)
  fp <- sum(predicted == 1 & actual == 0)
  fn <- sum(predicted == 0 & actual == 1)
  tibble(
    accuracy = (tp + tn) / length(actual),
    sensitivity = safe_div(tp, tp + fn),     # returners correctly predicted
    specificity = safe_div(tn, tn + fp),     # non returners correctly predicted
    precision = safe_div(tp, tp + fp),       # predicted returners who returned
    npv = safe_div(tn, tn + fn)              # predicted non returners who did not
  )
}

# Model comparison on the test set
model_comparison <- imap_dfr(fitted_models, function(m, name) {
  p <- predict(m, newdata = test_data, type = "response")
  tibble(model = name, AIC = AIC(m), test_auc = compute_auc(p, test_data$retained))
})

# Choose the cutoff on the TRAINING data (largest sensitivity + specificity),
# so the test set is not used to tune it.
cutoffs <- seq(0.05, 0.99, by = 0.01)
train_scored <- score_model(base_model, train_data)
train_cutoffs <- map_dfr(cutoffs, function(c) {
  class_metrics(train_scored$retained, as.integer(train_scored$predicted_probability >= c)) |>
    mutate(cutoff = c)
})
chosen_cutoff <- train_cutoffs |>
  mutate(youden = sensitivity + specificity - 1) |>
  slice_max(youden, n = 1, with_ties = FALSE) |>
  pull(cutoff)

test_scored <- score_model(base_model, test_data, cutoff = chosen_cutoff)

# Cutoff sweep on the test set for the report (class style)
test_cutoffs <- map_dfr(seq(0.05, 0.95, by = 0.05), function(c) {
  class_metrics(test_scored$retained, as.integer(test_scored$predicted_probability >= c)) |>
    mutate(cutoff = c)
})

confusion <- test_scored |>
  mutate(actual = if_else(retained == 1, "Returned", "Did not return"),
         predicted = if_else(predicted_class == 1, "Predicted return", "Predicted no return")) |>
  count(actual, predicted) |>
  pivot_wider(names_from = predicted, values_from = n, values_fill = 0)

test_metrics <- bind_rows(
  class_metrics(test_scored$retained, as.integer(test_scored$predicted_probability >= 0.5)) |>
    mutate(cutoff = 0.5),
  class_metrics(test_scored$retained, test_scored$predicted_class) |>
    mutate(cutoff = chosen_cutoff)
) |>
  mutate(auc = compute_auc(test_scored$predicted_probability, test_scored$retained)) |>
  relocate(cutoff)

# ROC curve points
roc_points <- map_dfr(c(0, sort(unique(test_scored$predicted_probability)), 1.01), function(c) {
  pred <- as.integer(test_scored$predicted_probability >= c)
  tibble(
    cutoff = c,
    true_positive_rate = sum(pred == 1 & test_scored$retained == 1) / sum(test_scored$retained == 1),
    false_positive_rate = sum(pred == 1 & test_scored$retained == 0) / sum(test_scored$retained == 0)
  )
})

# Calibration: predicted versus observed return rate by predicted probability
# group (quintiles, because the test set has few non returners)
calibration <- test_scored |>
  mutate(group = ntile(predicted_probability, 5)) |>
  group_by(group) |>
  summarise(households = n(),
            mean_predicted = mean(predicted_probability),
            observed = mean(retained),
            .groups = "drop")

# Performance by segment on the test set. AUC and specificity are reported only
# when a segment has at least 5 non returners (and 5 returners) in the test set.
segment_performance <- test_scored |>
  group_by(segment) |>
  summarise(
    households = n(),
    non_returners = sum(retained == 0),
    observed_rate = mean(retained),
    mean_predicted = mean(predicted_probability),
    auc = if (sum(retained == 0) >= 5 && sum(retained == 1) >= 5)
      compute_auc(predicted_probability, retained) else NA_real_,
    specificity = if (sum(retained == 0) >= 5)
      sum(predicted_class == 0 & retained == 0) / sum(retained == 0) else NA_real_,
    .groups = "drop"
  )

# Multicollinearity: variance inflation factor of each numeric predictor,
# VIF = 1 / (1 - R^2) from regressing the predictor on the other predictors.
vif_table <- function(model) {
  X <- model.matrix(model)[, -1, drop = FALSE]
  map_dfr(colnames(X), function(v) {
    r2 <- summary(lm(X[, v] ~ X[, colnames(X) != v]))$r.squared
    tibble(term = v, vif = 1 / (1 - r2))
  })
}
vif_base <- vif_table(base_model)
vif_base_cluster <- vif_table(fitted_models[["Base + cluster"]])
vif_base_pc <- vif_table(fitted_models[["Base + PC1 and PC2"]])

# Do the other variables add anything to recency and frequency? Same training
# and test sets as the base model.
recency_frequency_model <- glm(retained ~ log_recency + log_frequency,
                               data = train_data, family = binomial)
recency_frequency_auc <- compute_auc(
  predict(recency_frequency_model, newdata = test_data, type = "response"),
  test_data$retained
)

base_coefficients <- tidy(base_model, conf.int = TRUE, exponentiate = TRUE)

# Predicted probability for every household (model fitted on training data)
customers <- customers |>
  mutate(predicted_return = predict(base_model, newdata = model_data, type = "response"))

write_csv(model_comparison, "output/model_comparison.csv")
write_csv(test_metrics, "output/test_metrics.csv")
write_csv(segment_performance, "output/segment_performance.csv")
write_csv(bind_rows(vif_base |> mutate(model = "Base"),
                    vif_base_cluster |> mutate(model = "Base + cluster"),
                    vif_base_pc |> mutate(model = "Base + PC1 and PC2")),
          "output/vif.csv")

# Secondary model with demographics (Part 6.4). Demographics exist for only
# some households, and almost all of them returned, so a return model cannot
# be fitted on them. The secondary model predicts Oct to Dec spending instead
# and asks whether demographics add anything beyond behavior.
demo_data <- model_data |>
  filter(has_demographics) |>
  mutate(
    log_holdout_spend = log1p(holdout_spend),
    has_kids = as.integer(!as.character(kids_count) %in% c("0", "Unknown")),
    income_group = factor(case_when(
      income %in% c("Under 15K", "15-24K", "25-34K", "35-49K") ~ "Under 50K",
      income %in% c("50-74K", "75-99K") ~ "50K to 99K",
      TRUE ~ "100K and over"
    ), levels = c("Under 50K", "50K to 99K", "100K and over")),
    age_group = factor(case_when(
      age %in% c("19-24", "25-34") ~ "Under 35",
      age %in% c("35-44", "45-54") ~ "35 to 54",
      TRUE ~ "55 and over"
    ), levels = c("Under 35", "35 to 54", "55 and over"))
  )

demo_return_check <- tibble(
  group = c("All households", "Households with demographics"),
  households = c(nrow(model_data), nrow(demo_data)),
  did_not_return = c(sum(model_data$retained == 0), sum(demo_data$retained == 0)),
  return_rate = c(mean(model_data$retained), mean(demo_data$retained))
)

demo_train <- demo_data |> filter(!household_id %in% test_ids)
demo_test <- demo_data |> filter(household_id %in% test_ids)

behavior_terms <- ~ log_recency + log_frequency + log_monetary + trend + new_in_q3 +
  promo_item_share + coupon_item_share + private_label_share + share_fuel +
  campaigns_received
demo_terms <- ~ family_size + has_kids + income_group + age_group

spend_formulas <- list(
  "Behavior only" = update(behavior_terms, log_holdout_spend ~ .),
  "Demographics only" = update(demo_terms, log_holdout_spend ~ .),
  "Behavior + demographics" = update(behavior_terms, log_holdout_spend ~ . + family_size +
                                       has_kids + income_group + age_group)
)
spend_models <- map(spend_formulas, \(f) lm(f, data = demo_train))

spend_comparison <- imap_dfr(spend_models, function(m, name) {
  pred <- predict(m, newdata = demo_test)
  tibble(
    model = name,
    adj_r2_train = summary(m)$adj.r.squared,
    test_rmse = sqrt(mean((demo_test$log_holdout_spend - pred)^2)),
    test_r2 = cor(demo_test$log_holdout_spend, pred)^2
  )
})

# F test: do the demographic variables add to the behavior model?
demo_f_test <- anova(spend_models[["Behavior only"]], spend_models[["Behavior + demographics"]])
demo_f_p <- demo_f_test$`Pr(>F)`[2]

write_csv(spend_comparison, "output/demographic_spend_models.csv")

# How much do the results depend on two choices in the model?
# (1) The cap on the spending trend: refit the base model with other caps.
trend_cap_check <- map_dfr(c(2, 3, 5, Inf), function(cap) {
  capped <- model_data |> mutate(trend = pmin(replace_na(spend_trend, 1), cap))
  fit <- glm(base_formula, data = capped |> filter(!household_id %in% test_ids),
             family = binomial)
  held_out <- capped |> filter(household_id %in% test_ids)
  tibble(cap = cap,
         trend_p = summary(fit)$coefficients["trend", "Pr(>|z|)"],
         test_auc = compute_auc(predict(fit, newdata = held_out, type = "response"),
                                held_out$retained))
})

# (2) A 30% test set instead of the 20% in the class example: same seed and
# the same stratified split with 20%.
set.seed(167)
test_ids_20 <- model_data |>
  group_by(retained) |>
  slice_sample(prop = 0.20) |>
  ungroup() |>
  pull(household_id)
model_20 <- glm(base_formula, data = model_data |> filter(!household_id %in% test_ids_20),
                family = binomial)
test_20 <- model_data |> filter(household_id %in% test_ids_20)
split_share_check <- tibble(
  test_share = c(0.30, 0.20),
  test_households = c(nrow(test_data), nrow(test_20)),
  test_non_returners = c(sum(test_data$retained == 0), sum(test_20$retained == 0)),
  test_auc = c(compute_auc(test_scored$predicted_probability, test_scored$retained),
               compute_auc(predict(model_20, newdata = test_20, type = "response"),
                           test_20$retained))
)

write_csv(trend_cap_check, "output/trend_cap_check.csv")
write_csv(split_share_check, "output/split_share_check.csv")

# How much do the test results depend on the one random split? Repeat the
# stratified 70/30 split 200 times with other random draws, refit the base
# model on each training set, and record the test AUC. This runs last so it
# does not change the random numbers used for the main split above.
set.seed(2017)
split_check <- map_dfr(1:200, function(i) {
  ids <- model_data |>
    group_by(retained) |>
    slice_sample(prop = 0.30) |>
    ungroup() |>
    pull(household_id)
  refit <- glm(base_formula, data = model_data |> filter(!household_id %in% ids),
               family = binomial)
  held_out <- model_data |> filter(household_id %in% ids)
  tibble(split = i,
         auc = compute_auc(predict(refit, newdata = held_out, type = "response"),
                           held_out$retained))
})

split_summary <- tibble(
  splits = nrow(split_check),
  mean_auc = mean(split_check$auc),
  q05 = unname(quantile(split_check$auc, 0.05)),
  q25 = unname(quantile(split_check$auc, 0.25)),
  q75 = unname(quantile(split_check$auc, 0.75)),
  q95 = unname(quantile(split_check$auc, 0.95)),
  reported_auc = compute_auc(test_scored$predicted_probability, test_scored$retained)
)

write_csv(split_summary, "output/split_check.csv")
