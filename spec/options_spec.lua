-- Options, constants and error codes of newer libcurl versions.
--
-- These tests need no internet connection. A small server in the same process
-- answers the requests.

local curl = require "lcurl"
local socket = require "socket"

local WINDOWS = package.config:sub(1, 1) == "\\"
local FILE = WINDOWS and "file:///c:/windows/win.ini" or "file:///etc/passwd"

-- Refused by a libcurl that was built without the feature.
local NOT_AVAILABLE = {
   [curl.E_NOT_BUILT_IN] = true,
   [curl.E_UNKNOWN_OPTION] = true,
}

local function easyError(name)
   return curl.error(curl.ERROR_EASY, curl["E_" .. name])
end

describe("lcurl.easy options", function()
   local easy

   before_each(function() easy = curl.easy() end)
   after_each(function() easy:close() end)

   local VALUES = {
      aws_sigv4 = "aws:amz:eu-central-1:s3",
      ca_cache_timeout = 60,
      cainfo_blob = "-----BEGIN CERTIFICATE-----",
      doh_ssl_verifyhost = 0,
      doh_ssl_verifypeer = false,
      doh_ssl_verifystatus = true,
      ech = "false",
      haproxy_client_ip = "192.0.2.1",
      hsts = "hsts.txt",
      hsts_ctrl = curl.HSTS_ENABLE,
      httpsig_algorithm = curl.HTTPSIG_ED25519,
      httpsig_headers = "@method @path",
      httpsig_key = "key",
      httpsig_keyid = "id",
      mail_rcpt_allowfails = true,
      maxlifetime_conn = 60,
      mime_options = curl.MIMEOPT_FORMESCAPE,
      protocols_str = "http,https",
      proxy_cainfo_blob = "-----BEGIN CERTIFICATE-----",
      quick_exit = true,
      redir_protocols_str = "https",
      server_response_timeout = 10,
      server_response_timeout_ms = 1500,
      ssh_host_public_key_sha256 = "NDVkMTQxMGQ1ODdmMjQ3MjczYjAyOTY5MmRkMjVmNDQ=",
      ssl_signature_algorithms = "ecdsa_secp256r1_sha256",
      tcp_keepcnt = 3,
      upload_flags = curl.ULFLAG_DRAFT,
      ws_options = curl.WS_RAW_MODE,
   }

   for name, value in pairs(VALUES) do
      it("can be set and reset: " .. name, function()
         local number = assert.is_number(curl["OPT_" .. name:upper()])
         local function accepted(ok, err)
            if not ok and not NOT_AVAILABLE[err:no()] then error(err) end
         end
         accepted(pcall(easy["setopt_" .. name], easy, value))
         accepted(pcall(easy["unsetopt_" .. name], easy))
         accepted(pcall(easy.setopt, easy, number, value))
         accepted(pcall(easy.unsetopt, easy, number))
      end)
   end

   it("refuse a wrong protocol name", function()
      local ok, err = pcall(easy.setopt_protocols_str, easy, "http,nonsense")
      assert.is_false(ok)
      assert.equal(easyError "UNSUPPORTED_PROTOCOL", err)
   end)

   it("can be reset to the default of libcurl", function()
      -- libcurl refuses values outside the range of these options
      for _, name in ipairs { "stream_weight", "maxredirs", "tcp_keepidle",
                              "tcp_keepintvl", "maxage_conn", "headeropt" } do
         local ok, err = pcall(easy["unsetopt_" .. name], easy)
         if not ok and not NOT_AVAILABLE[err:no()] then error(err) end
      end
   end)
end)

describe("lcurl.easy after unsetopt", function()
   local server, url, easy

   before_each(function()
      server = assert(socket.bind("127.0.0.1", 0))
      server:settimeout(0)
      local _, port = server:getsockname()
      url = ("http://127.0.0.1:%d/"):format(port)
      easy = curl.easy { url = url, proxy = "", timeout = 10,
                         writefunction = function() end }
   end)

   after_each(function()
      easy:close()
      server:close()
   end)

   -- Runs the transfer, the server answers the request with `response`.
   -- Returns the header of the request and the error of the transfer.
   local function transfer(response)
      local multi = curl.multi()
      multi:add_handle(easy)
      local client, received, answered = nil, "", false
      local handle, _, err
      local deadline = socket.gettime() + 10
      repeat
         multi:perform()
         multi:wait(5)
         client = client or server:accept()
         if client and not answered then
            client:settimeout(0)
            local data, _, part = client:receive(65536)
            received = received .. (data or part or "")
            if received:find("\r\n\r\n", 1, true) then
               client:send(response)
               client:close()
               answered = true
            end
         end
         handle, _, err = multi:info_read(true)
      until handle ~= 0 or socket.gettime() > deadline
      multi:close()
      assert(handle ~= 0, "transfer not finished")
      return received, err
   end

   local function redirect(target)
      return "HTTP/1.1 302 Found\r\nLocation: " .. target
         .. "\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
   end

   -- A server must not be able to make the client read a local file.
   for _, name in ipairs { "redir_protocols", "redir_protocols_str" } do
      it("follows no redirect to a file: " .. name, function()
         local value = name == "redir_protocols" and curl.PROTO_ALL or "all"
         easy:setopt { followlocation = true, [name] = value }
         easy["unsetopt_" .. name](easy)
         local _, err = transfer(redirect(FILE))
         assert.equal(easyError "UNSUPPORTED_PROTOCOL", err)
      end)
   end

   it("keeps the headers from the proxy", function()
      easy:setopt { url = "http://example.com/", proxy = url, noproxy = "",
                    httpproxytunnel = true, httpheader = { "X-Secret: 1" },
                    headeropt = curl.HEADER_UNIFIED }
      easy:unsetopt_headeropt()
      local header = transfer "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n"
      assert.matches("^CONNECT example.com:80 ", header)
      assert.not_matches("X%-Secret", header)
   end)

   it("reports the new information", function()
      local _, err = transfer "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"
      assert.is_nil(err)
      assert.is_true(easy:getinfo_conn_id() >= 0)
      assert.is_true(easy:getinfo_xfer_id() >= 0)
      assert.is_true(easy:getinfo_posttransfer_time_t() > 0)
      assert.is_true(easy:getinfo(curl.INFO_QUEUE_TIME_T) >= 0)
      assert.equal(0, easy:getinfo_used_proxy())
      assert.equal(0, easy:getinfo_httpauth_used())
      assert.equal(2, easy:getinfo_size_delivered())
   end)
end)

describe("lcurl.multi options", function()
   it("can be set", function()
      local multi = curl.multi()
      multi:setopt_network_changed(curl.MNWC_CLEAR_ALL)
      multi:setopt { quick_exit = true, resolve_threads_max = 4 }
      multi:close()
   end)
end)

describe("lcurl.share options", function()
   it("know the newer kinds of data", function()
      local share = curl.share()
      for _, name in ipairs { "PSL", "HSTS" } do
         local kind = assert.is_number(curl["LOCK_DATA_" .. name])
         local ok, err = pcall(share.setopt_share, share, kind)
         assert(ok or err == curl.error(curl.ERROR_SHARE,
                                        curl.E_SHARE_NOT_BUILT_IN), err)
      end
      share:close()
   end)
end)

describe("lcurl.error", function()
   it("knows the names of newer codes", function()
      local NAMES = {
         [curl.ERROR_EASY] = { "E_", "SSL_CLIENTCERT", "UNRECOVERABLE_POLL",
                               "TOO_LARGE", "ECH_REQUIRED" },
         [curl.ERROR_MULTI] = { "E_MULTI_", "WAKEUP_FAILURE",
                                "BAD_FUNCTION_ARGUMENT", "ABORTED_BY_CALLBACK",
                                "UNRECOVERABLE_POLL" },
         [curl.ERROR_URL] = { "E_URL_", "BAD_HOSTNAME", "BAD_SCHEME",
                              "NO_ZONEID", "LACKS_IDN", "TOO_LARGE",
                              "BACKSLASH" },
      }
      for category, names in pairs(NAMES) do
         for i = 2, #names do
            local code = assert.is_number(curl[names[1] .. names[i]])
            assert.equal(names[i], curl.error(category, code):name())
         end
      end
   end)

   it("knows both names of a renamed code", function()
      assert.equal(curl.E_TELNET_OPTION_SYNTAX, curl.E_SETOPT_OPTION_SYNTAX)
      assert.equal("TELNET_OPTION_SYNTAX",
                   easyError "SETOPT_OPTION_SYNTAX":name())
   end)
end)

it("lcurl.url reports a missing zone id", function()
   local handle = curl.url()
   handle:set_url "http://[fe80::1]/"
   assert.equal(curl.null, handle:get_zoneid())
   handle:cleanup()
end)
