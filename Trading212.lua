--
-- MoneyMoney Extension for Trading 212 <https://trading212.com/>
-- https://github.com/teal-bauer/moneymoney-ext-trading212/
--

--
-- Copyright 2024, 2025 Teal Bauer <opensource+mm-t212@teal.is>
--
-- Licensed under the Apache License, Version 2.0 (the "License");
-- you may not use this file except in compliance with the License.
-- You may obtain a copy of the License at
--
--     http://www.apache.org/licenses/LICENSE-2.0
--
-- Unless required by applicable law or agreed to in writing, software
-- distributed under the License is distributed on an "AS IS" BASIS,
-- WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
-- See the License for the specific language governing permissions and
-- limitations under the License.
--

WebBanking{
  version     = 0.47,
  url         = "https://trading212.com/",
  services    = { "Trading 212" },
  description = "Trading 212"
}

local connection = Connection()
local auth_header
local api_origin = "https://live.trading212.com"
local equity_api_prefix = api_origin .. "/api/v0/equity/"

-- Rate limit state, refreshed from the x-ratelimit response headers.
-- MoneyMoney exposes response headers as the fifth return value of
-- connection:request(). If they are ever unavailable, throttling
-- falls back to the conservative fixed delay in the history fetchers.
local rate_limit = { remaining = nil, reset = nil }

function UpdateRateLimit(headers)
  if type(headers) ~= "table" then
    return
  end

  for key, value in pairs(headers) do
    local normalizedKey = string.lower(tostring(key))
    if normalizedKey == "x-ratelimit-remaining" then
      rate_limit.remaining = tonumber(value)
    elseif normalizedKey == "x-ratelimit-reset" then
      rate_limit.reset = tonumber(value)
    end
  end
end

function ThrottleForRateLimit()
  -- Sleep until the window resets when the budget is exhausted or
  -- nearly so. T212 reports `x-ratelimit-reset` as a Unix timestamp;
  -- if the value looks like a past point in time, the request-level
  -- backoff in ApiRequest() remains the safety net.
  if rate_limit.remaining ~= nil and rate_limit.remaining <= 1 and
     rate_limit.reset ~= nil then
    local wait = rate_limit.reset - os.time()
    if wait > 0 then
      print("Rate limit nearly exhausted - sleeping for " .. wait .. " seconds")
      MM.sleep(wait + 1)
    end
    rate_limit.remaining = nil
    rate_limit.reset = nil
  end
end

-- Helpers

function dump(o)
  if type(o) == 'table' then
    local s = '{ '
    for k, v in pairs(o) do
      if type(k) ~= 'number' then k = '"' .. k .. '"' end
      s = s .. '[' .. k .. '] = ' .. dump(v) .. ','
    end
    return s .. '} '
  else
    return tostring(o)
  end
end

function IsotimeToUnixtime(dateStr)
  -- Convert an ISO 8601 datetime to a Unix timestamp independently of the
  -- computer's local time zone. Trading 212 currently returns UTC ("Z"), but
  -- accepting explicit offsets keeps this helper usable for older responses.
  local Y, M, D, h, m, s = string.match(
    dateStr,
    "^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)"
  )
  if not Y then
    error("Invalid ISO 8601 datetime: " .. tostring(dateStr))
  end

  Y, M, D = tonumber(Y), tonumber(M), tonumber(D)
  h, m, s = tonumber(h), tonumber(m), tonumber(s)

  -- Howard Hinnant's days-from-civil algorithm, relative to 1970-01-01.
  local adjustedYear = Y
  if M <= 2 then adjustedYear = adjustedYear - 1 end
  local era = math.floor((adjustedYear >= 0 and adjustedYear or adjustedYear - 399) / 400)
  local yearOfEra = adjustedYear - era * 400
  local monthPrime = M + (M > 2 and -3 or 9)
  local dayOfYear = math.floor((153 * monthPrime + 2) / 5) + D - 1
  local dayOfEra = yearOfEra * 365 + math.floor(yearOfEra / 4) - math.floor(yearOfEra / 100) + dayOfYear
  local timestamp = (era * 146097 + dayOfEra - 719468) * 86400 + h * 3600 + m * 60 + s

  local sign, offsetHours, offsetMinutes = string.match(dateStr, "([-+])(%d%d):(%d%d)$")
  if sign then
    local offset = tonumber(offsetHours) * 3600 + tonumber(offsetMinutes) * 60
    if sign == "-" then offset = -offset end
    timestamp = timestamp - offset
  end

  return timestamp
end

-- Memoization
function Cached(key, ttl, updateFunction, ...)
  if not LocalStorage[key] then
    LocalStorage[key] = {}
  end

  local cacheEntry = LocalStorage[key]
  local cachedData = cacheEntry.data
  local expirationTime = cacheEntry.expires_at
  if cachedData and expirationTime and os.time() < expirationTime then
    return cachedData
  end

  local updatedData = updateFunction(...)

  cacheEntry.data = updatedData
  cacheEntry.expires_at = os.time() + ttl

  return updatedData
end

-- API wrapper with exponential backoff
function ApiRequest(url)
  if type(url) ~= "string" or string.sub(url, 1, #equity_api_prefix) ~= equity_api_prefix then
    error("Refusing to send Trading 212 credentials to an unexpected URL")
  end

  local max_attempts = 5
  local initial_delay = 5
  local response

  for attempt = 0, max_attempts do
    if attempt > 0 then
      local delay = initial_delay * (2 ^ (attempt - 1))
      print("Rate limit exceeded - sleeping for " .. delay .. " seconds")
      MM.sleep(delay)
    end
    local content, charset, mimeType, filename, headers = connection:request(
      "GET", url, "", "",
      {
        Accept = "application/json",
        Authorization = auth_header,
      }
    )
    response = JSON(content):dictionary()
    if response["error"] == 401 then
      error(LoginFailed)
    elseif response["error"] == 403 then
      error("Your API key does not have the correct scope(s) for this request @ " .. url)
    elseif response["code"] == "InternalError" then
      error("Internal server error, please try again later")
    elseif response["code"] == "BusinessException" and response["context"] and response["context"]["type"] == "TooManyRequests" then
      -- do nothing, restart loop
    else
      UpdateRateLimit(headers)
      return response
    end
  end

  -- fell through after max_attempts
  error("Request failed after " .. max_attempts .. " tries: " .. dump(response))
end

-- Data fetching methods
function FetchInstruments()
  local instruments_response = ApiRequest("https://live.trading212.com/api/v0/equity/metadata/instruments")
  local instruments_tbl = {}
  for k, v in pairs(instruments_response) do
    instruments_tbl[v["ticker"]] = v
  end
  return instruments_tbl
end

function FetchAccountInfo()
  return ApiRequest("https://live.trading212.com/api/v0/equity/account/info")
end

function FetchPortfolio()
  local response = ApiRequest("https://live.trading212.com/api/v0/equity/portfolio")
  local instruments = Cached("instruments", 86400, FetchInstruments)
  local securities = {}
  for k, v in pairs(response) do
    local instr = instruments[v["ticker"]]
    -- pies are shown separately
    local q = v["quantity"] - v["pieQuantity"]
    if q > 0.0 then
      table.insert(
        securities,
        {
          name = instr["name"],
          isin = instr["isin"],
          quantity = q,
          currencyOfQuantity = nil,
          purchasePrice = v["averagePrice"],
          currencyOfPurchasePrice = instr["currencyCode"],
          price = v["currentPrice"],
          currencyOfPrice = instr["currencyCode"],
          -- amount = (v["quantity"] * v["currentPrice"]) + v["ppl"] + v["fxPpl"],
          originalAmount = q * v["currentPrice"],
          currencyOfOriginalAmount = instr["currencyCode"],
          tradeTimestamp = IsotimeToUnixtime(v["initialFillDate"]),
        }
      )
    end

    -- String name: Bezeichnung des Wertpapiers
    -- String isin: ISIN
    -- String securityNumber: WKN
    -- Number quantity: Nominalbetrag oder Stückzahl
    -- String currencyOfQuantity: Währung bei Nominalbetrag oder nil bei Stückzahl
    -- Number purchasePrice: Kaufpreis oder Kaufkurs
    -- String currencyOfPurchasePrice: Von der Kontowährung abweichende Währung des Kaufpreises
    -- Number exchangeRateOfPurchasePrice: Wechselkurs zum Kaufzeitpunkt
    -- Number price: Aktueller Preis oder Kurs
    -- String currencyOfPrice: Von der Kontowährung abweichende Währung des Preises
    -- Number exchangeRateOfPrice: Aktueller Wechselkurs
    -- Number amount: Wert der Depotposition in Kontowährung
    -- Number originalAmount: Wert der Depotposition in Originalwährung
    -- String currencyOfOriginalAmount: Originalwährung
    -- String market: Name des Börsenplatzes
    -- Number tradeTimestamp: Notierungszeitpunkt; Die Angabe erfolgt in Form eines POSIX-Zeitstempels.
  end

  return securities
end

function FetchAccountCash()
  return ApiRequest("https://live.trading212.com/api/v0/equity/account/cash")
end

function TransactionTypeLabel(transactionType)
  local labels = {
    DEPOSIT = "Deposit",
    WITHDRAW = "Withdrawal",
    WITHDRAWAL = "Withdrawal",
    FEE = "Fee",
    TRANSFER = "Transfer",
    INTEREST_ON_FREE_CASH = "Interest on free cash"
  }
  if labels[transactionType] then
    return labels[transactionType]
  end

  local label = string.lower(string.gsub(transactionType or "transaction", "_", " "))
  return string.gsub(label, "^%l", string.upper)
end

function HistoryItemToTransaction(item)
  local timestamp = IsotimeToUnixtime(item["dateTime"])
  local label = TransactionTypeLabel(item["type"])
  local reference = item["reference"] and tostring(item["reference"]) or nil
  local purpose = label
  if reference and reference ~= "" then
    purpose = purpose .. "\nReference: " .. reference
  end

  return {
    name = "Trading 212",
    amount = tonumber(item["amount"]),
    currency = item["currency"],
    bookingDate = timestamp,
    valueDate = timestamp,
    purpose = purpose,
    bookingText = label,
    primanotaNumber = reference,
    booked = true
  }
end

function FetchTransactions(since)
  local url = api_origin .. "/api/v0/equity/history/transactions?limit=50"
  local transactions = {}
  local seenPages = {}
  local seenTransactions = {}

  while url do
    if seenPages[url] then
      error("Trading 212 returned a repeating transaction history page")
    end
    seenPages[url] = true

    ThrottleForRateLimit()
    local response = ApiRequest(url)
    if type(response["items"]) ~= "table" then
      error("Trading 212 returned an invalid transaction history response")
    end

    local pageIsNewestFirst = true
    local previousTimestamp
    local lastTimestamp
    for _, item in ipairs(response["items"]) do
      if item["amount"] ~= nil and item["dateTime"] ~= nil then
        local transaction = HistoryItemToTransaction(item)
        if previousTimestamp and transaction["bookingDate"] > previousTimestamp then
          pageIsNewestFirst = false
        end
        previousTimestamp = transaction["bookingDate"]
        lastTimestamp = transaction["bookingDate"]
        if not since or transaction["bookingDate"] >= since then
          local uniqueKey = item["reference"]
          if uniqueKey == nil or tostring(uniqueKey) == "" then
            uniqueKey = table.concat({
              tostring(item["type"]),
              tostring(item["dateTime"]),
              tostring(item["amount"]),
              tostring(item["currency"])
            }, "|")
          else
            uniqueKey = tostring(uniqueKey)
          end
          if not seenTransactions[uniqueKey] then
            seenTransactions[uniqueKey] = true
            table.insert(transactions, transaction)
          end
        end
      end
    end

    local nextPagePath = response["nextPagePath"]
    if since and pageIsNewestFirst and lastTimestamp and lastTimestamp < since then
      -- The API returns newest entries first. Its `time` query parameter
      -- cannot be supplied without a cursor, so filtering and stopping at
      -- the first older page is the only supported incremental strategy.
      url = nil
    elseif nextPagePath == nil or nextPagePath == "" or tostring(nextPagePath) == "null" then
      url = nil
    else
      if type(nextPagePath) ~= "string" or
         not string.match(nextPagePath, "^/api/v0/equity/history/transactions%?") then
        error("Trading 212 returned an unexpected transaction history page URL")
      end
      url = api_origin .. nextPagePath
    end

    -- Fallback for when MoneyMoney does not expose rate limit headers.
    if url and rate_limit.remaining == nil then MM.sleep(10) end
  end

  return transactions
end

function OrderItemToTransaction(item, account_currency)
  -- Synthesize a cash-side transaction from a filled order, so that
  -- purchases and sales are visible on the MoneyMoney cash account.
  -- Trading 212 does not list buy/sell movements in the transactions
  -- endpoint, so without this the cash account cannot be reconciled.
  -- The history/orders endpoint returns one item per fill:
  --   { "order": { id, side, status, instrument: {ticker, name, isin}, ... },
  --     "fill":  { id, quantity, price, filledAt, walletImpact: {netValue, ...} } }
  local order = item["order"]
  local fill = item["fill"]
  if type(order) ~= "table" or type(fill) ~= "table" then
    return nil
  end
  if order["status"] ~= "FILLED" or fill["filledAt"] == nil then
    return nil
  end

  local quantity = tonumber(fill["quantity"])
  local price = tonumber(fill["price"])
  if quantity == nil or price == nil then
    return nil
  end

  -- Prefer the wallet impact: it is denominated in the account
  -- currency and already includes fees and taxes.
  local total = nil
  local walletImpact = fill["walletImpact"]
  if type(walletImpact) == "table" then
    total = tonumber(walletImpact["netValue"])
  end
  if total == nil then
    total = math.abs(quantity * price)
  end

  local side = order["side"] or (quantity < 0 and "SELL" or "BUY")
  local action
  local amount
  if side == "SELL" then
    action = "Sale"
    amount = total
  else
    action = "Purchase"
    amount = -total
  end

  local instrument = order["instrument"] or {}
  local instrumentName = instrument["name"] or order["ticker"]
  local isin = instrument["isin"] or order["ticker"]
  local timestamp = IsotimeToUnixtime(fill["filledAt"])

  local reference = "T212ORD-" ..
    tostring(order["id"] or "") .. "-" .. tostring(fill["id"] or "")
  local purpose = table.concat({
    action .. ": " .. instrumentName,
    "ISIN: " .. isin,
    "Quantity: " .. tostring(fill["quantity"]),
    "Price: " .. tostring(fill["price"]),
    "Order: " .. reference
  }, "\n")

  return {
    name = "Trading 212",
    amount = amount,
    currency = account_currency,
    bookingDate = timestamp,
    valueDate = timestamp,
    purpose = purpose,
    bookingText = action,
    primanotaNumber = reference,
    booked = true
  }
end

function FetchOrders(since, account_currency)
  local url = api_origin .. "/api/v0/equity/history/orders?limit=50"
  local transactions = {}
  local seenPages = {}
  local seenOrders = {}

  while url do
    if seenPages[url] then
      error("Trading 212 returned a repeating order history page")
    end
    seenPages[url] = true

    ThrottleForRateLimit()
    local response = ApiRequest(url)
    if type(response["items"]) ~= "table" then
      error("Trading 212 returned an invalid order history response")
    end

    local pageIsNewestFirst = true
    local previousTimestamp
    local lastTimestamp
    for _, item in ipairs(response["items"]) do
      if type(item) ~= "table" then
        -- skip
      elseif type(item["fill"]) ~= "table" or item["fill"]["filledAt"] == nil then
        -- Orders without a fill (e.g. cancelled) carry no cash movement.
      else
        local timestamp = IsotimeToUnixtime(item["fill"]["filledAt"])
        if previousTimestamp and timestamp > previousTimestamp then
          pageIsNewestFirst = false
        end
        previousTimestamp = timestamp
        lastTimestamp = timestamp
        if not since or timestamp >= since then
          local order = item["order"] or {}
          local fill = item["fill"]
          local uniqueKey = "T212ORD-" .. tostring(
            order["id"] or ""
          ) .. "-" .. tostring(
            fill["id"] or
            table.concat({
              tostring(order["ticker"]),
              tostring(fill["filledAt"]),
              tostring(fill["quantity"]),
              tostring(fill["price"])
            }, "|")
          )
          if not seenOrders[uniqueKey] then
            seenOrders[uniqueKey] = true
            local transaction = OrderItemToTransaction(item, account_currency)
            if transaction then
              table.insert(transactions, transaction)
            end
          end
        end
      end
    end

    local nextPagePath = response["nextPagePath"]
    if since and pageIsNewestFirst and lastTimestamp and lastTimestamp < since then
      -- The API returns newest entries first; same incremental strategy
      -- as the transaction history.
      url = nil
    elseif nextPagePath == nil or nextPagePath == "" or tostring(nextPagePath) == "null" then
      url = nil
    else
      if type(nextPagePath) ~= "string" or
         not string.match(nextPagePath, "^/api/v0/equity/history/orders%?") then
        error("Trading 212 returned an unexpected order history page URL")
      end
      url = api_origin .. nextPagePath
    end

    -- Fallback for when MoneyMoney does not expose rate limit headers.
    if url and rate_limit.remaining == nil then MM.sleep(10) end
  end

  return transactions
end

function FetchPies()
  -- [
  --   {
  --     "cash": 0,
  --     "dividendDetails": {
  --       "gained": 0,
  --       "inCash": 0,
  --       "reinvested": 0
  --     },
  --     "id": 0,
  --     "progress": 0.5,
  --     "result": {
  --       "investedValue": 0,
  --       "result": 0,
  --       "resultCoef": 0,
  --       "value": 0
  --     },
  --     "status": "AHEAD"
  --   }
  -- ]
  return ApiRequest("https://live.trading212.com/api/v0/equity/pies")
end

function FetchPie(pie_id)
  -- {
  --   "instruments": [
  --     {
  --       "currentShare": 0,
  --       "expectedShare": 0,
  --       "issues": [
  --         {
  --           "name": "DELISTED",
  --           "severity": "IRREVERSIBLE"
  --         }
  --       ],
  --       "ownedQuantity": 0,
  --       "result": {
  --         "investedValue": 0,
  --         "result": 0,
  --         "resultCoef": 0,
  --         "value": 0
  --       },
  --       "ticker": "string"
  --     }
  --   ],
  --   "settings": {
  --     "creationDate": "2019-08-24T14:15:22Z",
  --     "dividendCashAction": "REINVEST",
  --     "endDate": "2019-08-24T14:15:22Z",
  --     "goal": 0,
  --     "icon": "Home",
  --     "id": 0,
  --     "initialInvestment": 0,
  --     "instrumentShares": {
  --       "property1": 0,
  --       "property2": 0
  --     },
  --     "name": "string",
  --     "pubicUrl": "string"
  --   }
  -- }
  return ApiRequest("https://live.trading212.com/api/v0/equity/pies/" .. tostring(pie_id))
end

function PieToPortfolio(pie_info)
  local instruments = Cached("instruments", 86400, FetchInstruments)
  local securities = {}
  for k, v in pairs(pie_info["instruments"]) do
    local instr = instruments[v["ticker"]]
    -- Average purchase price per share: invested value (API-provided) divided
    -- by owned quantity. The pies endpoint has no averagePrice field (unlike
    -- /equity/portfolio), so MoneyMoney cannot show performance without this.
    local purchasePrice = nil
    local ownedQty = tonumber(v["ownedQuantity"])
    local investedValue = tonumber(v["result"]["priceAvgInvestedValue"])
    if investedValue ~= nil and ownedQty ~= nil and ownedQty > 0 then
      purchasePrice = investedValue / ownedQty
    end
    table.insert(
      securities,
      {
        name = instr["name"],
        isin = instr["isin"],
        quantity = v["ownedQuantity"],
        amount = v["result"]["priceAvgValue"],
        purchasePrice = purchasePrice,
        originalAmount = v["result"]["priceAvgInvestedValue"],
        currencyOfOriginalAmount = instr["currencyCode"],
      }
    )
  end

  return securities
end

-- WebBanking API impl

function SupportsBank(protocol, bankCode)
  return protocol == ProtocolWebBanking and bankCode == "Trading 212"
end

function InitializeSession(protocol, bankCode, username, reserved, password)
  -- Trading212 API uses HTTP Basic Auth with API Key (username) and API Secret (password)
  -- Support "key:secret" format in username field for single-field input
  local api_key, api_secret
  if (password == nil or password == "") and string.find(username, ":") then
    api_key, api_secret = string.match(username, "([^:]+):(.+)")
  else
    api_key = username
    api_secret = password
  end

  local credentials = api_key .. ":" .. api_secret
  auth_header = "Basic " .. MM.base64(credentials)

  MM.printStatus("Getting account information")
  Cached("account_info", 86400, FetchAccountInfo)

  MM.printStatus("Getting available instruments")
  Cached("instruments", 86400, FetchInstruments)

  return nil
end

function ListAccounts(knownAccounts)
  MM.printStatus("Fetching accounts")
  local account_info = Cached("account_info", 86400, FetchAccountInfo)
  local acct_no = tostring(account_info["id"])
  local accounts = {
    {
      name = "Cash",
      accountNumber = acct_no,
      subAccount = "CASH",
      currency = account_info["currencyCode"],
      type = AccountTypeSavings
    },
    {
      name = "Portfolio",
      accountNumber = acct_no,
      subAccount = "PORTFOLIO",
      currency = account_info["currencyCode"],
      type = AccountTypePortfolio,
      portfolio = true
    }
  }

  local pies = Cached("pies", 60, FetchPies)
  for k, v in pairs(pies) do
    MM.sleep(2)
    local pie_detail = Cached("pie_" .. tostring(v["id"]), 60, FetchPie, v["id"])
    print(dump(pie_detail["settings"]))
    local piesAccount = {
      name = "Pie " .. pie_detail["settings"]["name"],
      accountNumber = acct_no,
      subAccount = "PIE_" .. tostring(v["id"]),
      currency = account_info["currencyCode"],
      type = AccountTypePortfolio,
      portfolio = true
    }
    table.insert(accounts, piesAccount)
  end

  return accounts
end

function RefreshAccount(account, since)
  MM.printStatus("Refreshing account " .. account["accountNumber"] .. "/" .. account["subAccount"])

  -- Free cash and its cash movements (including interest on free cash).
  -- Orders are imported as synthetic cash movements so the account
  -- reconciles: deposits in, purchases out, sales and interest in.
  if account["subAccount"] == "CASH" then
    local account_cash = Cached("account_cash", 10, FetchAccountCash)
    MM.printStatus("Fetching transaction history")
    local transactions = FetchTransactions(since)
    MM.printStatus("Fetching order history")
    local account_info = Cached("account_info", 86400, FetchAccountInfo)
    local order_transactions = FetchOrders(since, account_info["currencyCode"])
    for _, transaction in ipairs(order_transactions) do
      table.insert(transactions, transaction)
    end
    return { balance = account_cash["free"], transactions = transactions }
  end

  -- Main portfolio
  if account["subAccount"] == "PORTFOLIO" then
    MM.printStatus("Fetching Portfolio")
    local portfolio = Cached("portfolio", 60, FetchPortfolio)
    return { securities = portfolio }
  end

  -- Pies
  if account["subAccount"]:sub(1,3) == "PIE" then
    local pie_id = account["subAccount"]:sub(5, #account["subAccount"])
    local pie_detail = Cached("pie_" .. pie_id, 60, FetchPie, pie_id)
    local pie_as_portfolio = PieToPortfolio(pie_detail)
    return { securities = pie_as_portfolio }
  end

  return nil
end

function EndSession()
  -- Logout - nothing to do.
end
