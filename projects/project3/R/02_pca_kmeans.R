# Parts 3 to 5: PCA and k-means on the household behavior variables, and the
# business segments built from the clusters.
# Requires `customers` from R/01_build_customer_data.R.

library(tidyverse)
library(cluster)

set.seed(167)

# Variables used for PCA and k-means. Counts and money are strongly right
# skewed, so they are log transformed before standardizing; otherwise a few
# very large households would dominate the components and the clusters.
# avg_basket is left out: it equals monetary / frequency, so its log is an
# exact linear combination of log_monetary and log_frequency.
# Only three of the seven department shares are used: the seven shares add up
# to 1, so they cannot all be included. Which three to keep (fuel, produce,
# drug store and general merchandise) is a judgment; the sensitivity check at
# the end of this script shows how much the clusters change with other choices.
pca_input <- customers |>
  transmute(
    log_recency = log1p(recency),
    log_frequency = log(frequency),
    log_monetary = log(monetary),
    log_product_diversity = log(product_diversity),
    category_count,
    active_weeks,
    promo_item_share,
    coupon_item_share,
    private_label_share,
    share_fuel,
    share_produce,
    share_drug_gm
  )

pca_model <- prcomp(pca_input, center = TRUE, scale. = TRUE)

# The sign of a component is arbitrary. Orient PC1 so that higher spending
# gives a higher score, and PC2 so that a higher private label share gives a
# higher score. Distances, and therefore the clusters, are unchanged.
orient <- c(sign(pca_model$rotation["log_monetary", "PC1"]),
            sign(pca_model$rotation["private_label_share", "PC2"]))
pca_model$rotation[, 1:2] <- sweep(pca_model$rotation[, 1:2], 2, orient, `*`)
pca_model$x[, 1:2] <- sweep(pca_model$x[, 1:2], 2, orient, `*`)

pca_variance <- tibble(
  component = paste0("PC", seq_along(pca_model$sdev)),
  variance = pca_model$sdev^2,
  proportion = variance / sum(variance),
  cumulative = cumsum(proportion)
)

pca_loadings <- as_tibble(pca_model$rotation, rownames = "variable")

# Check of the avg_basket exclusion: with log(avg_basket) added as a thirteenth
# variable, the last component has zero variance, because the variable is an
# exact combination of two others.
redundancy_check <- prcomp(cbind(pca_input, log_avg_basket = log(customers$avg_basket)),
                           center = TRUE, scale. = TRUE)
avg_basket_last_variance <- min(redundancy_check$sdev^2)

# Number of components kept for k-means: the smallest number that explains
# at least 80% of the variance in the standardized variables.
n_pcs <- which(pca_variance$cumulative >= 0.80)[1]

pca_scores <- as_tibble(pca_model$x) |>
  mutate(household_id = customers$household_id)

cluster_input <- pca_model$x[, 1:n_pcs]
cluster_dist <- dist(cluster_input)

# Adjusted Rand index: agreement between two clusterings (1 = identical)
adjusted_rand <- function(a, b) {
  tab <- table(a, b)
  n <- sum(tab)
  sum_cells <- sum(choose(tab, 2))
  sum_rows <- sum(choose(rowSums(tab), 2))
  sum_cols <- sum(choose(colSums(tab), 2))
  expected <- sum_rows * sum_cols / choose(n, 2)
  maximum <- (sum_rows + sum_cols) / 2
  (sum_cells - expected) / (maximum - expected)
}

# Every k-means fit goes through this helper: nstart = 25 as in the class
# notes, and iter.max = 100 instead of the default of 10. kmeans() gives a
# warning when a start does not converge, so the helper counts the fits and
# the warnings. The report can then say from this run whether all converged.
kmeans_fits <- 0
kmeans_warnings <- 0
run_kmeans <- function(x, k) {
  kmeans_fits <<- kmeans_fits + 1
  withCallingHandlers(
    kmeans(x, centers = k, nstart = 25, iter.max = 100),
    warning = function(w) {
      kmeans_warnings <<- kmeans_warnings + 1
      invokeRestart("muffleWarning")
    }
  )
}

# Compare k = 2 to 6. Stability: refit each k with 10 different seeds
# (each with nstart = 25) and compare every refit with the seed 167 solution.
kmeans_diagnostics <- map_dfr(2:6, function(k) {
  set.seed(167)
  base_fit <- run_kmeans(cluster_input, k)
  refits <- map_dbl(1:10, function(s) {
    set.seed(1000 + s)
    refit <- run_kmeans(cluster_input, k)
    adjusted_rand(base_fit$cluster, refit$cluster)
  })
  tibble(
    k = k,
    total_withinss = base_fit$tot.withinss,
    variation_explained = base_fit$betweenss / base_fit$totss,
    avg_silhouette = mean(silhouette(base_fit$cluster, cluster_dist)[, "sil_width"]),
    smallest_cluster_pct = min(table(base_fit$cluster)) / length(base_fit$cluster),
    stability_ari = mean(refits)
  )
})

# Rule for k, set before looking at the profiles:
#   1. k >= 3, because the budget needs at least three different actions
#      (protect, grow, low touch); k = 2 is still reported for comparison.
#   2. every cluster holds at least 5% of households, so each segment is large
#      enough to receive its own campaign and to evaluate.
#   3. the solution is stable (mean adjusted Rand index at least 0.8).
#   Among the k values that pass, choose the highest average silhouette.
k_candidates <- kmeans_diagnostics |>
  filter(k >= 3, smallest_cluster_pct >= 0.05, stability_ari >= 0.8)
k_rule_met <- nrow(k_candidates) > 0
if (!k_rule_met) {
  k_candidates <- kmeans_diagnostics |> filter(k >= 3)
}
chosen_k <- k_candidates |> slice_max(avg_silhouette, n = 1, with_ties = FALSE) |> pull(k)

set.seed(167)
final_kmeans <- run_kmeans(cluster_input, chosen_k)

# Number clusters by median spending (1 = highest) so the numbering is stable
cluster_order <- tibble(raw = final_kmeans$cluster, monetary = customers$monetary) |>
  group_by(raw) |>
  summarise(median_monetary = median(monetary), .groups = "drop") |>
  arrange(desc(median_monetary)) |>
  mutate(cluster = row_number())

customers <- customers |>
  mutate(raw_cluster = final_kmeans$cluster) |>
  left_join(cluster_order |> select(raw, cluster), by = c("raw_cluster" = "raw")) |>
  select(-raw_cluster) |>
  left_join(pca_scores |> select(household_id, PC1, PC2, PC3, PC4, PC5), by = "household_id")

# Business segments. Clusters are the starting point; one rule is added on
# top: valuable households (any cluster except the lowest) whose Jul to Sep
# spending pace fell below half of their Jan to Jun pace are moved to their
# own segment, because they need a different action (win back) than steady
# households in the same cluster.
slipping_threshold <- 0.5

customers <- customers |>
  mutate(
    slipping = cluster < chosen_k & !is.na(spend_trend) & spend_trend < slipping_threshold,
    segment = case_when(
      cluster == chosen_k ~ "Low engagement",
      slipping ~ "Valuable but slipping",
      cluster == 1 ~ "VIP loyal",
      TRUE ~ "Growth regulars"
    ),
    segment = factor(segment, levels = c("VIP loyal", "Growth regulars",
                                         "Valuable but slipping", "Low engagement"))
  )

segment_profiles <- customers |>
  group_by(segment) |>
  summarise(
    clusters = paste(sort(unique(cluster)), collapse = ", "),
    households = n(),
    pct = n() / nrow(customers),
    median_recency = median(recency),
    median_frequency = median(frequency),
    median_monetary = median(monetary),
    median_spend_trend = median(spend_trend, na.rm = TRUE),
    median_products = median(product_diversity),
    median_categories = median(category_count),
    mean_PC1 = mean(PC1),
    mean_PC2 = mean(PC2),
    return_rate = mean(retained),
    median_holdout_spend = median(holdout_spend),
    # Oct to Dec spending relative to the household's own Jan to Sep pace
    # (1 = same pace). Used only to check the labels, not to define them.
    median_holdout_pace = median(holdout_spend / (monetary / 3)),
    median_q3_pace = median((q3_spend / 3) / (monetary / 9)),
    .groups = "drop"
  )

# Does the slipping label depend on the exact threshold? Rebuild the group
# with thresholds of 0.4 and 0.6 and compare its Oct to Dec pace with the
# steady households in the same clusters. This is a check; the rule stays at 0.5.
threshold_check <- map_dfr(c(0.4, 0.5, 0.6), function(th) {
  customers |>
    filter(cluster < chosen_k) |>
    mutate(below = !is.na(spend_trend) & spend_trend < th,
           holdout_pace = holdout_spend / (monetary / 3)) |>
    summarise(
      threshold = th,
      households_below = sum(below),
      share_of_all_households = sum(below) / nrow(customers),
      holdout_pace_below = median(holdout_pace[below]),
      holdout_pace_steady = median(holdout_pace[!below]),
      return_rate_below = mean(retained[below])
    )
})

cluster_profiles <- customers |>
  group_by(cluster) |>
  summarise(
    households = n(),
    pct = n() / nrow(customers),
    median_recency = median(recency),
    median_frequency = median(frequency),
    median_monetary = median(monetary),
    median_avg_basket = median(avg_basket),
    median_products = median(product_diversity),
    median_categories = median(category_count),
    promo_share = mean(promo_item_share),
    coupon_share = mean(coupon_item_share),
    private_label = mean(private_label_share),
    fuel_share = mean(share_fuel),
    mean_PC1 = mean(PC1),
    mean_PC2 = mean(PC2),
    return_rate = mean(retained),
    median_holdout_spend = median(holdout_spend),
    .groups = "drop"
  )

# Does the choice of input matter? The scores are not rescaled, so each
# component keeps its own variance and PC1 has the most weight. Compare the
# chosen solution with k-means on the 12 standardized variables, the other
# input allowed in the project instructions.
set.seed(167)
kmeans_standardized <- run_kmeans(scale(pca_input), chosen_k)
input_check <- tibble(
  pc1_variance = pca_variance$variance[1],
  input_variance = sum(pca_variance$variance[1:n_pcs]),
  pc1_share_of_input = pc1_variance / input_variance,
  ari_standardized_vs_scores = adjusted_rand(kmeans_standardized$cluster, final_kmeans$cluster)
)

# How much do the clusters depend on choices made before clustering? Each
# alternative is fitted with the same seed and compared with the chosen
# solution (adjusted Rand index, 1 = identical clusters).
alternative_clusters <- function(x) {
  set.seed(167)
  run_kmeans(x, chosen_k)$cluster
}

# (1) the number of component scores kept
score_count_check <- map_dfr(c(3, 4, 6, 7), function(n) {
  tibble(scores = n,
         variance_kept = pca_variance$cumulative[n],
         ari = adjusted_rand(alternative_clusters(pca_model$x[, 1:n]), final_kmeans$cluster))
})

# (2) which department shares enter the PCA
share_sets <- list(
  "All six shares except grocery" = c("share_fuel", "share_produce", "share_drug_gm",
                                      "share_meat", "share_meat_pckgd", "share_other"),
  "Fuel, meat, drug store" = c("share_fuel", "share_meat", "share_drug_gm"),
  "Fuel, other, drug store" = c("share_fuel", "share_other", "share_drug_gm"),
  "Grocery, fuel, drug store" = c("share_grocery", "share_fuel", "share_drug_gm"),
  "No department shares" = character(0)
)
share_choice_check <- imap_dfr(share_sets, function(shares, label) {
  x <- bind_cols(pca_input |> select(-starts_with("share_")),
                 customers |> select(all_of(shares)))
  p <- prcomp(x, center = TRUE, scale. = TRUE)
  n <- which(cumsum(p$sdev^2) / sum(p$sdev^2) >= 0.80)[1]
  tibble(shares = label, scores = n,
         ari = adjusted_rand(alternative_clusters(p$x[, 1:n]), final_kmeans$cluster))
})

# (3) the minimum cluster size in the rule for k
k_for_minimum <- function(min_share) {
  kmeans_diagnostics |>
    filter(k >= 3, smallest_cluster_pct >= min_share, stability_ari >= 0.8) |>
    slice_max(avg_silhouette, n = 1, with_ties = FALSE) |>
    pull(k)
}
min_size_check <- tibble(minimum = c(0.02, 0.03, 0.05, 0.10)) |>
  mutate(chosen_k = map_int(minimum, k_for_minimum))

# What are the small clusters that appear at k = 4 and k = 5? They fail the 5%
# size rule; this only describes them. Same seed and settings as the
# diagnostics above, so these are the same solutions.
small_clusters <- map_dfr(4:5, function(k) {
  set.seed(167)
  fit <- run_kmeans(cluster_input, k)
  customers |>
    mutate(k = k, k_cluster = fit$cluster) |>
    group_by(k, k_cluster) |>
    summarise(households = n(),
              pct = n() / nrow(customers),
              fuel_share = mean(share_fuel),
              private_label = mean(private_label_share),
              coupon_share = mean(coupon_item_share),
              promo_share = mean(promo_item_share),
              .groups = "drop") |>
    filter(pct < 0.05) |>
    select(-k_cluster)   # the raw label number is arbitrary
})

# Number of k-means fits in this script and how many gave a warning
kmeans_run_check <- tibble(fits = kmeans_fits, starts_per_fit = 25, warnings = kmeans_warnings)

write_csv(kmeans_run_check, "output/kmeans_run_check.csv")
write_csv(score_count_check, "output/score_count_check.csv")
write_csv(share_choice_check, "output/share_choice_check.csv")
write_csv(min_size_check, "output/min_size_check.csv")
write_csv(input_check, "output/kmeans_input_check.csv")
write_csv(small_clusters, "output/small_clusters.csv")
write_csv(pca_variance, "output/pca_variance.csv")
write_csv(pca_loadings, "output/pca_loadings.csv")
write_csv(kmeans_diagnostics, "output/kmeans_diagnostics.csv")
write_csv(cluster_profiles, "output/cluster_profiles.csv")
write_csv(segment_profiles, "output/segment_profiles.csv")
write_csv(threshold_check, "output/slipping_threshold_check.csv")
