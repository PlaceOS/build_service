require "./spec_helper"

module PlaceOS::Api
  describe Driver do
    client = AC::SpecHelper.client
    namespace = Driver::NAMESPACE[0]
    json_headers = HTTP::Headers{
      "Content-Type" => "application/json",
    }
    uri = URI.encode_www_form("drivers/place/private_helper.cr")
    params = HTTP::Params{
      "url"    => "https://github.com/placeos/private-drivers",
      "branch" => "master",
      "commit" => "057e4e1cf6eadc2af0699d9f0fd5470baf6f7011",
    }

    describe "build/" do
      it "request-id and date headers are set properly" do
        resp = client.get("#{namespace}/", headers: json_headers)
        resp.body.should eq({health: "ok"}.to_json)
        resp.headers["Date"].should_not be_nil
        resp.headers["X-Request-ID"].should_not be_nil
      end

      it "returns details of service" do
        resp = client.get("#{namespace}/version", headers: json_headers)
        resp.body.should eq({
          version:    VERSION,
          build_time: BUILD_TIME,
          commit:     BUILD_COMMIT,
          service:    APP_NAME,
        }.to_json)
      end

      it "rejects builds from non-http(s) repositories with a 404" do
        {"file:///etc", "/var/lib/repo", "ssh://github.com/placeos/drivers"}.each do |url|
          prms = HTTP::Params{"url" => url, "branch" => "master", "commit" => "abcxyzaa"}
          resp = client.post("#{namespace}/#{Api.arch}/#{uri}?#{prms}")
          resp.status_code.should eq 404
          resp.body.should be_empty
        end
      end

      it "rejects builds from unreachable repositories with a 404" do
        prms = HTTP::Params{"url" => "http://127.0.0.1:1/placeos/drivers", "branch" => "master", "commit" => "abcxyzaa"}
        resp = client.post("#{namespace}/#{Api.arch}/#{uri}?#{prms}")
        resp.status_code.should eq 404
        resp.body.should be_empty
      end

      it "request to compile driver should handle git failure" do
        prms = HTTP::Params{
          "url"    => "https://github.com/placeos/private-drivers",
          "branch" => "master",
          "commit" => "abcxyzaa",
        }

        resp = client.post("#{namespace}/#{Api.arch}/#{uri}?#{prms}")
        resp.status_code.should eq 202

        task = TaskStatus.from_json(resp.body)
        location = "#{namespace}/#{Api.arch}/task/#{task.id}"
        hdr = resp.headers["Content-Location"]?
        hdr.should_not be_nil
        location.should eq(hdr)

        task.state.in?(Api::State::Pending, Api::State::Running, Api::State::Error).should be_true
        task.repo.should eq("https://github.com/placeos/private-drivers")
        task.driver.should eq("drivers/place/private_helper.cr")
        task.branch.should eq("master")
        task.commit.should eq("abcxyzaa")

        loop do
          resp = client.get(location)
          task = TaskStatus.from_json(resp.body)
          break if task.completed?
          resp.status_code.should eq 200
          sleep 5.seconds
        end
        resp.status_code.should eq 200
        task.state.to_s.should eq("error")
      end

      it "it should compile driver" do
        # checks if a driver has been compiled? which hasn't yet
        resp = client.get("#{namespace}/metadata/#{uri}1?#{params}")
        resp.status_code.should eq 404

        resp = client.post("#{namespace}/#{Api.arch}/#{uri}?#{params}")
        resp.status_code.should eq 202
        second = client.post("#{namespace}/#{Api.arch}/#{uri}?#{params}")
        second.status_code.should eq 202

        t1 = TaskStatus.from_json(resp.body)
        t2 = TaskStatus.from_json(second.body)

        # the same task, though it may have started running between requests
        t2.id.should eq(t1.id)

        task = TaskStatus.from_json(resp.body)
        location = "#{namespace}/#{Api.arch}/task/#{task.id}"
        hdr = resp.headers["Content-Location"]?
        hdr.should_not be_nil
        location.should eq(hdr)

        task.state.in?(Api::State::Pending, Api::State::Running, Api::State::Done).should be_true
        task.repo.should eq("https://github.com/placeos/private-drivers")
        task.driver.should eq("drivers/place/private_helper.cr")
        task.branch.should eq("master")
        task.commit.should eq("057e4e1cf6eadc2af0699d9f0fd5470baf6f7011")

        loop do
          resp = client.get(location)
          task = TaskStatus.from_json(resp.body)
          break if task.completed?
          resp.status_code.should eq 200
          sleep 5.seconds
        end
        resp.status_code.should eq 303
        task.state.to_s.should eq("done")

        location = "#{namespace}/#{Api.arch}/compiled/#{uri}?#{params}"
        hdr = resp.headers["Location"]?
        hdr.should_not be_nil
        location.should eq(hdr)

        resp = client.get(location)
        resp.status_code.should eq 200
        json = JSON.parse(resp.body).as_h
        {"size", "md5", "modified", "url", "link_expiry"}.each do |k|
          json.has_key?(k).should be_true
        end

        # checks if a driver has been compiled
        resp = client.get("#{namespace}/#{Api.arch}/compiled/#{uri}?#{params}")
        resp.status_code.should eq 200
        json = JSON.parse(resp.body).as_h
        {"size", "md5", "modified", "url", "link_expiry"}.each do |k|
          json.has_key?(k).should be_true
        end

        # every architecture is built, cross-compiled when it isn't this host's
        Api.build_arches.size.should eq(Api::TARGET_TRIPLES.size) if ENV["EXPECT_CROSS_COMPILE"]?
        Api.build_arches.each do |build_arch|
          resp = client.get("#{namespace}/#{build_arch}/compiled/#{uri}?#{params}")
          resp.status_code.should eq 200
        end

        endpoint = PlaceOS::Api::AWS_S3_ENDPOINT
        endpoint.should_not be_nil
        json["url"].as_s.should start_with(endpoint.to_s)
        # compiled driver should return metadata
        resp = client.get("#{namespace}/metadata/#{uri}?#{params}")
        resp.status_code.should eq 200
        JSON.parse(resp.body) # doing it to ensure we are receiving valid JSON
        # compiled driver should return defaults
        resp = client.get("#{namespace}/defaults/#{uri}?#{params}")
        resp.status_code.should eq 200
        JSON.parse(resp.body) # doing it to ensure we are receiving valid JSON
      end

      it "should handle duplicate request" do
        prms = HTTP::Params{
          "url"    => "https://github.com/placeos/private-drivers",
          "branch" => "master",
          "commit" => "duplicaterequest",
        }

        with_paused_task_runner do
          resp = client.post("#{namespace}/#{Api.arch}/#{uri}?#{prms}")
          resp.status_code.should eq 202

          task = TaskStatus.from_json(resp.body)

          # send same request again
          resp = client.post("#{namespace}/#{Api.arch}/#{uri}?#{prms}")
          resp.status_code.should eq 202
          task2 = TaskStatus.from_json(resp.body)
          task2.id.should eq(task.id)
        end
      end

      it "should share a task between requests for different architectures" do
        prms = HTTP::Params{
          "url"    => "https://github.com/placeos/private-drivers",
          "branch" => "master",
          "commit" => "multiarchrequest",
        }

        with_paused_task_runner do
          ids = Api::TARGET_TRIPLES.keys.map do |build_arch|
            resp = client.post("#{namespace}/#{build_arch}/#{uri}?#{prms}")
            resp.status_code.should eq 202
            TaskStatus.from_json(resp.body).id
          end
          ids.uniq.size.should eq 1
        end
      end

      it "should supersede a pending task when a force=true request arrives" do
        prms = HTTP::Params{
          "url"    => "https://github.com/placeos/private-drivers",
          "branch" => "master",
          "commit" => "supersededforce",
        }

        with_paused_task_runner do
          resp = client.post("#{namespace}/#{Api.arch}/#{uri}?#{prms}")
          resp.status_code.should eq 202
          original = TaskStatus.from_json(resp.body)

          forced_prms = prms.dup
          forced_prms["force"] = "true"
          resp = client.post("#{namespace}/#{Api.arch}/#{uri}?#{forced_prms}")
          resp.status_code.should eq 202
          forced = TaskStatus.from_json(resp.body)

          forced.id.should_not eq(original.id)

          original_status = Api.task_status(original.id)
          original_status.try(&.state).should eq(Api::State::Cancelled)
          original_status.try(&.message).should eq("Superseded by forced compile request")
        end
      end

      it "should return a list of pending jobs" do
        with_paused_task_runner do
          ids = 0.upto(3).map do |i|
            prms = HTTP::Params{
              "url"    => "https://github.com/placeos/private-drivers",
              "branch" => "master",
              "commit" => "pendinglist#{i}",
            }
            resp = client.post("#{namespace}/#{Api.arch}/#{uri}?#{prms}")
            resp.status_code.should eq 202
            TaskStatus.from_json(resp.body).id
          end.to_a

          resp = client.get("#{namespace}/monitor")
          resp.status_code.should eq 200
          queue = Array(TaskStatus).from_json(resp.body).map(&.id)
          ids.each { |id| queue.should contain(id) }
        end
      end

      it "should handle undone jobs on startup" do
        repo = "https://github.com/placeos/private-drivers"
        driver = "drivers/place/private_helper.cr"

        # a task that was still queued when the service stopped
        pending = Task.new(repo, "master", driver, Api.arch, "undonepending")
        Api.add_job(pending)
        pending.update_status

        # a task that was mid-compilation when the service stopped
        running = Task.new(repo, "master", driver, Api.arch, "undonerunning")
        Api.add_job(running)
        Api.update_status(running.id, running.checksum, Api::State::Running, "Compiling driver #{driver}")

        # recover into a runner that is never started, so nothing runs
        runner = TaskRunner.new(1)
        Api.recover_incomplete_tasks(runner)

        runner.has?(pending.id).should be_true
        Api.task_status(pending.id).try(&.state).should eq(Api::State::Pending)

        runner.has?(running.id).should be_false
        Api.task_status(running.id).try(&.state).should eq(Api::State::Cancelled)
        Api.task_status(running.id).try(&.message).should eq("Job cancelled due to process kill")
      end

      it "should return with 404 when cancelling a non pending jobs" do
        code = TOTP.generate_number_string(Api::TOTP_SECRET)
        auth_headers = HTTP::Headers{
          "Authorization" => Base64.strict_encode(":#{code}"),
        }

        client.delete("#{namespace}/cancel/abcxyze", headers: auth_headers).status_code.should eq(404)
      end

      it "cancelling a job should return 401 if unauthorized" do
        client.delete("#{namespace}/cancel/abcxyz").status_code.should eq(401)
      end

      it "should cancel pending jobs" do
        prms = HTTP::Params{
          "url"    => "https://github.com/placeos/private-drivers",
          "branch" => "master",
          "commit" => "cancelpending",
          "force"  => "true",
        }

        with_paused_task_runner do
          resp = client.post("#{namespace}/#{Api.arch}/#{uri}?#{prms}")
          resp.status_code.should eq 202
          task = TaskStatus.from_json(resp.body)

          code = TOTP.generate_number_string(Api::TOTP_SECRET)
          auth_headers = HTTP::Headers{
            "Authorization" => Base64.strict_encode(":#{code}"),
          }

          resp = client.delete("#{namespace}/cancel/#{task.id}", headers: auth_headers)
          resp.status_code.should eq 200
          status = JSON.parse(resp.body).as_h
          status["status"].should eq("success")
          status["message"].should eq("Job with id #{task.id} cancelled successfully")

          Api.task_status(task.id).try(&.state).should eq(Api::State::Cancelled)
          Api.running?(task.id).should be_false
        end
      end
    end
  end
end
