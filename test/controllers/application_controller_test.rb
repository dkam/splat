# frozen_string_literal: true

require "test_helper"
require "action_view/testing/resolvers"

class ApplicationControllerTest < ActionDispatch::IntegrationTest
  JSON_ONLY = {"Accept" => "application/json"}

  # This was a 500, which any bot could cause.
  test "the login page asked for as JSON is a 406" do
    get login_path, headers: JSON_ONLY
    assert_response :not_acceptable

    get login_path
    assert_response :success
  end

  test "a form that's shown again, asked for as JSON, is a 406" do
    post projects_path, params: {project: {name: ""}}, headers: JSON_ONLY
    assert_response :not_acceptable

    post projects_path, params: {project: {name: ""}}
    assert_response :unprocessable_entity
  end

  test "a page we don't have in any format is still an error" do
    with_login_templates({}) do
      assert_raises(ActionView::MissingTemplate) { get login_path }
    end
  end

  # The page is there, so it's not the format that's wrong.
  test "a page with a partial missing is still an error" do
    with_login_templates("login/index.json.erb" => "<%= render 'login/form' %>", "login/_form.html.erb" => "") do
      assert_raises(ActionView::Template::Error) { get login_path, headers: JSON_ONLY }
    end
  end

  private

  def with_login_templates(templates)
    original = OidcAuthController._view_paths
    OidcAuthController._view_paths = ActionView::PathSet.new([ActionView::FixtureResolver.new(templates)])
    yield
  ensure
    OidcAuthController._view_paths = original
  end
end
