# Project 3: Customer Segmentation, Retention, and a 1 Million Dollar Marketing Plan

Math 167R, San Jose State University. Boseong Kang.

**Question:** What kinds of customers does a grocery retailer have, which of them will come back, and how should a marketing budget of 1,000,000 dollars be divided among them?

**Full report:** <https://boseongkang.github.io/rproject/projects/project3/project3.html> (opens in the browser). The same file is [`project3.html`](project3.html) in this folder; GitHub does not display an HTML file of this size, so use the link or download the file. Source: [`project3.qmd`](project3.qmd).

## Summary

Using the full dunnhumby Complete Journey transactions (1,469,307 rows, 2017), I built one row per household from January to September and checked whether each household made a purchase from October to December. 94.2% of the 2,446 households returned, so the analysis focuses on where marketing can change behavior rather than on who will come back.

1. **PCA:** one dimension, overall engagement (frequency, spending, product breadth, recency), explains 41.7% of the variation. A second dimension separates store brand, fuel, and discount shoppers from produce and drug store shoppers.
2. **K-means:** k = 3 was chosen by a rule set in advance (at least three groups, every group at least 5% of households, stable across random starts). The clusters are high, middle, and low engagement; the average silhouette (0.22) shows they summarize a continuous range of customers rather than separate natural groups.
3. **Segments:** adding a spending trend rule to the clusters gives four segments: VIP loyal (38.5% of households, 73.5% of spending), Growth regulars, Valuable but slipping (spending pace fell to about a third), and Low engagement.
4. **Logistic regression:** recency and frequency predict return (test AUC 0.88; across 200 other random splits the AUC averaged 0.875). The default cutoff of 0.5 finds almost none of the households that leave, so the cutoff is chosen on the training data (0.93). Adding PCA scores or clusters does not improve the model, and adding the PCA scores causes severe multicollinearity (the VIF of PC1 is 70.8).
5. **Budget:** 45% Growth regulars, 25% Valuable but slipping, 25% VIP loyal, 5% Low engagement. VIP households return at 99.6%, and all 34 VIP households that received no campaign at all still returned, so the most money goes where marketing can still change behavior. Each segment keeps a random 10% control group to measure the effect.

## How to reproduce

1. Install the packages once in R:

   ```r
   install.packages(c("completejourney", "tidyverse", "lubridate", "broom", "cluster", "knitr", "scales"))
   ```

2. From this folder, render the report in a terminal:

   ```
   quarto render project3.qmd
   ```

   The first render downloads the full transaction table with `completejourney::get_transactions()` and caches it in `data/transactions_full.rds` (ignored by git). Later renders read the cache.

Run the render from this folder (not from the repository root), because the scripts use paths relative to `projects/project3/`.

All random steps use fixed seeds (`set.seed(167)` for the main fits), and dates are taken in the time zone stored with the timestamps, so repeated renders produce the same numbers.

## Files

| Path | Contents |
|---|---|
| `project3.qmd` | Report source. Its setup chunk runs the four scripts below, then the report shows the results. The appendix of the report reproduces the scripts. |
| `project3.html` | Rendered report (self contained, `embed-resources: true`) |
| `R/01_build_customer_data.R` | Part 2: imports transactions, defines the observation and holdout periods, builds one row per household and the `retained` outcome, checks what the purchase filter removes, and compares the full data with `transactions_sample` |
| `R/02_pca_kmeans.R` | Parts 3 to 5: PCA, k-means diagnostics for k = 2 to 6, a count of convergence warnings, comparison with k-means on the standardized variables, checks of how much the clusters depend on choices made before clustering, the small clusters at k = 4 and k = 5, cluster and segment profiles, threshold check for the segment rule |
| `R/03_logistic.R` | Part 6: train and test split, logistic regression, cutoff choice, ROC, calibration, segment performance, model comparison, VIF, a model with recency and frequency only, checks of the trend cap and the test set share, repeated split check, secondary model with demographics |
| `R/04_budget.R` | Part 7: segment evidence, campaign check, recovery of the slipping segment with and without a campaign, the change in spending from one quarter to the next by segment, households flagged by the model and a check of the flag inside segments, where spending and churn are across households ranked by spending, the budget allocation, and each segment's budget compared with what the segment spent in 2017 |
| `data/customers.rds` | The household level table (one row per household) |
| `output/` | Result tables written by the scripts (CSV), including `household_segments.csv` with the cluster, segment, and predicted return probability of every household |

The analysis is split into numbered scripts so each part can be read on its own, and so the executive summary and budget at the top of the report can use results computed later in the analysis.

## How the git repository is structured

This project lives in the course repository [`boseongkang/rproject`](https://github.com/boseongkang/rproject) on the `main` branch, with one folder per project:

```
rproject/
├── README.md              course index with links to each project
├── .nojekyll              tells GitHub Pages to serve the files as they are
├── projects/
│   ├── project1/          Project 1 (Central Limit Theorem study)
│   └── project3/          this project
│       ├── project3.qmd
│       ├── project3.html
│       ├── README.md
│       ├── R/
│       ├── data/
│       └── output/
```

The repository is served with GitHub Pages from the `main` branch, which is how the rendered report linked at the top opens in the browser.

Project 2 (Yelp New Orleans) is in its own repository, [`boseongkang/yelp`](https://github.com/boseongkang/yelp), which has its own GitHub Pages site.

Parts 1 and 2 were committed first as a progress checkpoint, and the remaining parts were committed after the full report was rendered and checked.

`projects/project3/.gitignore` keeps the cached transaction table (`data/transactions_full.rds`, which can be downloaded again with `get_transactions()`) and `class_notes/` (the instructor's course files used as references) out of the repository, along with Quarto and macOS working files.
