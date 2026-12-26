-- Options and callbacks of the easy handle and the form.
--
-- These tests need no internet connection. A small server in the same process
-- answers the requests.

local curl = require "lcurl"
local socket = require "socket"

local WINDOWS = package.config:sub(1, 1) == "\\"
local GIB5 = 5000000000   -- does not fit into 32 bits

describe("lcurl.easy", function()
   local server, url, easy

   before_each(function()
      server = assert(socket.bind("127.0.0.1", 0))
      server:settimeout(0)
      local _, port = server:getsockname()
      url = ("http://127.0.0.1:%d/"):format(port)
      easy = curl.easy {
         url = url, proxy = "", timeout = 10,
         writefunction = function() end,
      }
   end)

   after_each(function()
      easy:close()
      server:close()
   end)

   -- Runs the transfer until the server has the header and a body that matches
   -- `pattern`. Returns both. The transfer is not completed.
   local function request(pattern)
      local multi = curl.multi()
      multi:add_handle(easy)
      local client, received = nil, ""
      local deadline = socket.gettime() + 10
      local header, body, complete
      repeat
         multi:perform()
         multi:wait(5)
         client = client or server:accept()
         if client then
            client:settimeout(0)
            local data, _, part = client:receive(65536)
            received = received .. (data or part or "")
            header, body = received:match "^(.-\r\n)\r\n(.*)$"
            complete = header and body:find(pattern)
         end
      until complete or socket.gettime() > deadline
      multi:remove_handle(easy)
      multi:close()
      if client then client:close() end
      assert(complete, "request not received")
      return header, body
   end

   describe("blob options", function()
      local NAMES = {
         "sslcert_blob", "sslkey_blob", "issuercert_blob",
         "proxy_sslcert_blob", "proxy_sslkey_blob", "proxy_issuercert_blob",
      }

      for _, name in ipairs(NAMES) do
         it("accept a string: " .. name, function()
            local set, unset = "setopt_" .. name, "unsetopt_" .. name
            assert.equal(easy, easy[set](easy, ("certificate\0"):rep(10)))
            assert.equal(easy, easy[set](easy, curl.null))
            assert.equal(easy, easy[unset](easy))
         end)
      end

      it("reach the TLS library", function()
         easy:setopt_url((url:gsub("^http:", "https:")))
         easy:setopt_sslcert_blob "not a certificate"
         easy:setopt_sslkey_blob "not a key"
         local ok, err = pcall(easy.perform, easy)
         assert.is_false(ok)
         assert.equal(curl.error(curl.ERROR_EASY, curl.E_SSL_CERTPROBLEM), err)
      end)
   end)

   describe("sizes of more than 4 GiB", function()
      it("work with resume_from_large", function()
         easy:setopt_resume_from_large(GIB5)
         assert.matches("\r\nRange: bytes=5000000000%-\r\n", (request ""))
      end)

      it("work with infilesize_large", function()
         easy:setopt { upload = true, infilesize_large = GIB5,
                       readfunction = function() return "" end }
         assert.matches("\r\nContent%-Length: 5000000000\r\n", (request ""))
      end)

      it("are accepted by the other options", function()
         for _, name in ipairs { "maxfilesize_large", "max_send_speed_large",
                                 "max_recv_speed_large" } do
            assert.equal(easy, easy["setopt_" .. name](easy, GIB5))
            assert.equal(easy, easy["unsetopt_" .. name](easy))
         end
      end)

      it("are refused by options with 32 bits", function()
         local ok, err = pcall(easy.setopt_infilesize, easy, GIB5)
         assert.equal(not WINDOWS, ok)
         if WINDOWS then assert.matches("number out of range", err) end
      end)
   end)

   it("forgets the size of an upload after unsetopt", function()
      for _, name in ipairs { "infilesize", "infilesize_large" } do
         easy:setopt { upload = true, [name] = 100,
                       readfunction = function() return nil end }
         easy["unsetopt_" .. name](easy)
         local header = request ""
         assert.not_matches("\r\nContent%-Length:", header)
         assert.matches("\r\nTransfer%-Encoding: chunked\r\n", header)
      end
   end)

   describe("postfields", function()
      it("sends the whole string", function()
         easy:setopt_postfields "a\0b"
         local header, body = request "^..."
         assert.matches("\r\nContent%-Length: 3\r\n", header)
         assert.equal("a\0b", body)
      end)

      it("sends the first bytes only", function()
         easy:setopt_postfields("abcdef", 4)
         local header, body = request "^...."
         assert.matches("\r\nContent%-Length: 4\r\n", header)
         assert.equal("abcd", body)
      end)

      it("refuses a length outside the string", function()
         assert.has_error(function() easy:setopt_postfields("abc", 4) end)
         assert.has_error(function() easy:setopt_postfields("abc", -1) end)
      end)
   end)

   it("sends all data of a readfunction with several results", function()
      local size
      easy:setopt { post = true, httpheader = { "Expect:" },
                    readfunction = function(n)
                       if size then return nil end
                       size = n + 1000
                       -- gsub also returns the number of replacements
                       return ("x"):rep(size):gsub("x", "y")
                    end }
      -- the body is chunked, a chunk of size 0 is the end
      local _, body = request "\r\n0\r\n\r\n$"
      assert.equal(size, select(2, body:gsub("y", "")))
   end)
end)

describe("lcurl.form", function()
   it("survives a refused stream", function()
      local form = curl.form()
      for _ = 1, 3 do
         assert.has_error(function()
            form:add_stream("na\0me", "file", "text/plain", { "X-A: b" }, 5,
                            function() end)
         end)
      end
      form:add_content("a", "b")
      assert.matches('name="a"', form:get())
      form:free()
   end)
end)
