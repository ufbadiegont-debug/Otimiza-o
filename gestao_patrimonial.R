# ==============================================================================
# SISTEMA DE GESTÃO PATRIMONIAL INSTITUCIONAL (MASTER v4.4 - FINAL)
# ==============================================================================

if (!require("pacman")) install.packages("pacman")
pacman::p_load(
  yfR, tidyverse, lubridate, data.table, zoo, plotly, ggcorrplot, patchwork,
  scales, tidyquant, PerformanceAnalytics, xts, RiskPortfolios, jsonlite, viridis
)

# --- 1. AQUISIÇÃO E TRATAMENTO DE DADOS ---
cat("--- 1/6 Coletando Dados ---\n")

tickers <- c("BOVA11.SA", "IVVB11.SA", "IMAB11.SA")
data_inicio <- Sys.Date() - years(8)
valor_investido <- 100000
carteira_atual_pesos <- c(0.20, 0.20, 0.60)

setup <- tryCatch({
  df_ativos <- yf_get(tickers, first_date = data_inicio)
  url_cdi_json <- paste0(
    "https://api.bcb.gov.br/dados/serie/bcdata.sgs.12/dados?formato=json&dataInicial=",
    format(data_inicio, "%d/%m/%Y"), "&dataFinal=", format(Sys.Date(), "%d/%m/%Y")
  )
  df_cdi <- fromJSON(url_cdi_json) %>%
    mutate(date = dmy(data), cdi_diario = as.numeric(valor) / 100) %>%
    select(date, cdi_diario) %>%
    arrange(date) %>%
    complete(date = seq(min(date), max(date), by = "day")) %>%
    fill(cdi_diario, .direction = "downup")
  list(ativos = df_ativos, cdi = df_cdi)
}, error = function(e) return(NULL))

if (is.null(setup)) {
  df_ativos <- yf_get(tickers, first_date = data_inicio)
  datas_ref <- seq(data_inicio, Sys.Date(), by = "day")
  df_cdi_fix <- data.frame(date = datas_ref, cdi_diario = (1.10^(1 / 252) - 1))
  setup <- list(ativos = df_ativos, cdi = df_cdi_fix)
}

df_retornos <- setup$ativos %>%
  select(ticker, ref_date, price_adjusted) %>%
  pivot_wider(id_cols = ref_date, names_from = ticker, values_from = price_adjusted) %>%
  mutate(across(-ref_date, ~ .x / lag(.x) - 1)) %>%
  drop_na()

df_cdi_alinhado <- setup$cdi %>%
  filter(date %in% df_retornos$ref_date) %>%
  arrange(date)

# --- 2. OTIMIZAÇÃO E FRONTEIRA EFICIENTE ---
cat("--- 2/6 Otimização e Fronteira de Markowitz ---\n")

dados_num <- as.matrix(df_retornos %>% select(-ref_date))
cov_shrunk <- RiskPortfolios::covEstimation(dados_num, control = list(type = "lw")) * 252
exp_ret <- colMeans(dados_num) * 252

df_excess <- df_retornos %>%
  inner_join(df_cdi_alinhado, by = c("ref_date" = "date")) %>%
  mutate(across(all_of(tickers), ~ .x - cdi_diario)) %>%
  select(all_of(tickers))

set.seed(42)
n_sim <- 100000
w_matrix <- matrix(runif(n_sim * ncol(dados_num), 0.0, 1.0), nrow = n_sim)
w_matrix <- w_matrix / rowSums(w_matrix)

port_returns <- w_matrix %*% exp_ret
port_risks <- sqrt(rowSums((w_matrix %*% cov_shrunk) * w_matrix))
mean_excess <- colMeans(df_excess) * 252
sharpe_ratios <- (w_matrix %*% mean_excess) / port_risks

idx_max_sharpe <- which.max(sharpe_ratios)
idx_min_var <- which.min(port_risks)
pesos_finais <- w_matrix[idx_max_sharpe, ]
names(pesos_finais) <- tickers

# --- 3. BACKTEST E MÉTRICAS ---
cat("--- 3/6 Processando Performance ---\n")

port_rets <- as.matrix(df_retornos[, -1]) %*% pesos_finais
bench_ret <- df_retornos$BOVA11.SA

backtest_df <- data.frame(date = df_retornos$ref_date, ret_port = port_rets) %>%
  inner_join(df_cdi_alinhado, by = c("date" = "date")) %>%
  mutate(
    Acum_Port = cumprod(1 + ret_port) * valor_investido,
    Acum_CDI = cumprod(1 + cdi_diario) * valor_investido,
    Drawdown = (Acum_Port / cummax(Acum_Port)) - 1
  )

up_cap <- mean(port_rets[bench_ret > 0]) / mean(bench_ret[bench_ret > 0])
down_cap <- mean(port_rets[bench_ret < 0]) / mean(bench_ret[bench_ret < 0])
alpha_acum <- (tail(backtest_df$Acum_Port, 1) / valor_investido - 1) -
  (tail(cumprod(1 + bench_ret), 1) - 1)
var_95 <- PerformanceAnalytics::VaR(
  xts(port_rets, order.by = df_retornos$ref_date),
  p = 0.95,
  method = "historical"
)

# --- 4. DASHBOARD VISUAL ---
cat("--- 4/6 Gerando Dashboard ---\n")
formato_br <- label_number(prefix = "R$ ", big.mark = ".", decimal.mark = ",")
formato_pct <- label_percent(decimal.mark = ",", big.mark = ".")

# G1: Evolução
g1 <- ggplot(backtest_df, aes(x = date)) +
  geom_line(aes(y = Acum_Port, color = "Carteira"), size = 0.8) +
  geom_line(aes(y = Acum_CDI, color = "CDI"), linetype = "dashed") +
  scale_y_continuous(labels = formato_br) +
  labs(title = "Evolução Patrimonial", x = NULL, y = NULL) +
  theme_minimal()

# G2: Fronteira Eficiente
df_fronteira <- data.frame(Risco = port_risks, Retorno = port_returns, Sharpe = sharpe_ratios)
g_front <- ggplot(df_fronteira, aes(x = Risco, y = Retorno, color = Sharpe)) +
  geom_point(alpha = 0.2, size = 0.5) +
  scale_color_viridis_c(option = "viridis") +
  geom_point(
    aes(x = port_risks[idx_max_sharpe], y = port_returns[idx_max_sharpe]),
    color = "red",
    size = 3,
    shape = 18
  ) +
  geom_point(
    aes(x = port_risks[idx_min_var], y = port_returns[idx_min_var]),
    color = "white",
    size = 3,
    shape = 18
  ) +
  scale_x_continuous(labels = formato_pct) +
  scale_y_continuous(labels = formato_pct) +
  labs(
    title = "Fronteira Eficiente",
    subtitle = "Vermelho: Max Sharpe | Branco: Min Var",
    x = "Volatilidade (Risco)",
    y = "Retorno Esperado"
  ) +
  theme_minimal()

# G3: Drawdown
g_dd <- ggplot(backtest_df, aes(x = date, y = Drawdown)) +
  geom_area(fill = "#d9534f", alpha = 0.4) +
  scale_y_continuous(labels = formato_pct) +
  theme_minimal() +
  labs(title = "Drawdown Histórico", x = NULL, y = NULL)

# G4: Correlação
g_corr <- ggcorrplot(cor(df_retornos[, -1]), type = "lower", lab = TRUE, title = "Correlação") +
  theme(legend.position = "none")

layout_final <- (g1 | g_front) / (g_dd | g_corr) +
  plot_annotation(title = "Sistema de Gestão Patrimonial v4.4")
print(layout_final)

# --- 5. RELATÓRIO TEXTUAL ---
cat("\n==========================================================\n")
cat("          METRICAS E ALOCAÇÃO FINAL \n")
cat("==========================================================\n")
print(data.frame(Ticker = tickers, Peso = paste0(round(pesos_finais * 100, 2), "%")))
cat("\nTaxa Livre de Risco (Média):", round(mean(df_cdi_alinhado$cdi_diario) * 252 * 100, 2), "% p.a.")
cat("\nTurnover Necessário:", round(sum(abs(pesos_finais - carteira_atual_pesos)) / 2 * 100, 2), "%")
cat("\nAlpha vs Ibovespa:", round(alpha_acum * 100, 2), "%")
cat("\nUpside/Downside Capture:", round(up_cap * 100, 1), "% / ", round(down_cap * 100, 1), "%")
cat("\nVaR Diário (95%):", round(var_95 * 100, 2), "%")
cat("\n==========================================================\n")
