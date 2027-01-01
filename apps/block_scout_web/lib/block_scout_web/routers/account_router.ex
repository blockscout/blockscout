# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.Routers.AccountRouter do
  @moduledoc """
  Router for account-related requests
  """
  use BlockScoutWeb, :router

  alias BlockScoutWeb.Account.API.V2.{
    AddressController,
    AuthenticateController,
    EmailController,
    TagsController,
    UserController
  }

  alias BlockScoutWeb.Plug.{CheckAccountAPI, CheckAccountWeb}

  @max_query_string_length 5_000

  # Fits a full sync of settings in one PATCH: 100 settings with 64-byte keys and 2048-byte values
  # (see Explorer.ThirdPartyIntegrations.Keycloak) even if every byte is JSON-escaped as \uXXXX,
  # plus 64 bytes per setting for quotes, separators and whitespace
  @max_settings_body_length 100 * (6 * (64 + 2048) + 64)

  pipeline :account_web do
    plug(
      Plug.Parsers,
      parsers: [:urlencoded, {:multipart, file_length: 100_000}, :json],
      length: 100_000,
      query_string_length: @max_query_string_length,
      pass: ["*/*"],
      json_decoder: JSON
    )

    plug(BlockScoutWeb.Plug.Logger, application: :block_scout_web)
    plug(:accepts, ["html"])
    plug(:fetch_session)
    plug(:fetch_flash)
    plug(CheckAccountWeb)
    plug(:protect_from_forgery)
    plug(BlockScoutWeb.CSPHeader)
    plug(BlockScoutWeb.ChecksumAddress)
  end

  pipeline :account_api_v2_parsers do
    plug(
      Plug.Parsers,
      parsers: [:urlencoded, {:multipart, file_length: 100_000}, :json],
      length: 100_000,
      query_string_length: @max_query_string_length,
      pass: ["*/*"],
      json_decoder: JSON
    )
  end

  # Settings accept only JSON. The whole body is nested under "_json", so that the controller can
  # tell a JSON object from other JSON values without forbidding "_json" as a setting key.
  # Other content types pass through with unfetched body params and are rejected by the controller.
  pipeline :account_api_v2_settings_parsers do
    plug(
      Plug.Parsers,
      parsers: [:json],
      nest_all_json: true,
      length: @max_settings_body_length,
      query_string_length: @max_query_string_length,
      pass: ["*/*"],
      json_decoder: JSON
    )
  end

  pipeline :account_api_v2 do
    plug(BlockScoutWeb.Plug.Logger, application: :api_v2)
    plug(:accepts, ["json"])
    plug(:fetch_session)
    plug(:protect_from_forgery)
    plug(CheckAccountAPI)
    plug(OpenApiSpex.Plug.PutApiSpec, module: BlockScoutWeb.Specs.Private)
  end

  pipeline :account_api_v2_no_protect_from_forgery do
    plug(CheckAccountAPI)

    plug(
      Plug.Parsers,
      parsers: [:urlencoded, {:multipart, file_length: 20_000_000}, :json],
      length: 20_000_000,
      query_string_length: @max_query_string_length,
      pass: ["*/*"],
      json_decoder: JSON
    )

    plug(BlockScoutWeb.Plug.Logger, application: :api_v2)
    plug(:accepts, ["json"])
    plug(OpenApiSpex.Plug.PutApiSpec, module: BlockScoutWeb.Specs.Private)
  end

  scope "/auth", BlockScoutWeb do
    pipe_through(:account_web)

    get("/profile", Account.AuthController, :profile)
    get("/logout", Account.AuthController, :logout)
    get("/:provider", Account.AuthController, :request)
    get("/:provider/callback", Account.AuthController, :callback)
  end

  scope "/", BlockScoutWeb do
    pipe_through(:account_web)

    resources("/tag_address", Account.TagAddressController,
      only: [:index, :new, :create, :delete],
      as: :tag_address
    )

    resources("/tag_transaction", Account.TagTransactionController,
      only: [:index, :new, :create, :delete],
      as: :tag_transaction
    )

    resources("/watchlist", Account.WatchlistController,
      only: [:show],
      singleton: true,
      as: :watchlist
    )

    resources("/watchlist_address", Account.WatchlistAddressController,
      only: [:new, :create, :edit, :update, :delete],
      as: :watchlist_address
    )

    resources("/api_key", Account.ApiKeyController,
      only: [:new, :create, :edit, :update, :delete, :index],
      as: :api_key
    )

    resources("/custom_abi", Account.CustomABIController,
      only: [:new, :create, :edit, :update, :delete, :index],
      as: :custom_abi
    )
  end

  scope "/v2/user", as: :account_v2 do
    pipe_through([:account_api_v2_settings_parsers, :account_api_v2])

    get("/settings", UserController, :get_settings)
    patch("/settings", UserController, :update_settings)
  end

  scope "/v2", as: :account_v2 do
    pipe_through([:account_api_v2_parsers, :account_api_v2])

    get("/authenticate", AuthenticateController, :authenticate_get)
    post("/authenticate", AuthenticateController, :authenticate_post)

    get("/get_csrf", UserController, :get_csrf)

    scope "/address" do
      post("/link", AddressController, :link_address)
    end

    scope "/email" do
      get("/resend", EmailController, :resend_email)
      post("/link", EmailController, :link_email)
    end

    scope "/user" do
      get("/info", UserController, :info)

      get("/watchlist", UserController, :watchlist)
      delete("/watchlist/:id", UserController, :delete_watchlist)
      post("/watchlist", UserController, :create_watchlist)
      put("/watchlist/:id", UserController, :update_watchlist)

      get("/api_keys", UserController, :api_keys)
      delete("/api_keys/:api_key", UserController, :delete_api_key)
      post("/api_keys", UserController, :create_api_key)
      put("/api_keys/:api_key", UserController, :update_api_key)

      get("/custom_abis", UserController, :custom_abis)
      delete("/custom_abis/:id", UserController, :delete_custom_abi)
      post("/custom_abis", UserController, :create_custom_abi)
      put("/custom_abis/:id", UserController, :update_custom_abi)

      scope "/tags" do
        get("/address/", UserController, :tags_address)
        get("/address/:id", UserController, :tags_address)
        delete("/address/:id", UserController, :delete_tag_address)
        post("/address/", UserController, :create_tag_address)
        put("/address/:id", UserController, :update_tag_address)

        get("/transaction/", UserController, :tags_transaction)
        get("/transaction/:id", UserController, :tags_transaction)
        delete("/transaction/:id", UserController, :delete_tag_transaction)
        post("/transaction/", UserController, :create_tag_transaction)
        put("/transaction/:id", UserController, :update_tag_transaction)
      end
    end
  end

  scope "/v2" do
    pipe_through([:account_api_v2_parsers, :account_api_v2])

    scope "/tags" do
      get("/address/:address_hash", TagsController, :tags_address)

      get("/transaction/:transaction_hash", TagsController, :tags_transaction)
    end
  end

  scope "/v2" do
    pipe_through(:account_api_v2_no_protect_from_forgery)

    post("/authenticate_via_wallet", AuthenticateController, :authenticate_via_wallet)
    get("/authenticate_via_dynamic", AuthenticateController, :authenticate_via_dynamic)
    post("/send_otp", AuthenticateController, :send_otp)
    post("/confirm_otp", AuthenticateController, :confirm_otp)
    get("/siwe_message", AuthenticateController, :siwe_message)
  end
end
