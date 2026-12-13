// =============================================================================
// RCA Agent Integration — add this to your existing Jenkinsfile
// =============================================================================
// This shows the ADDITIONS needed in 04-Jenkins/ci-pipeline/Jenkinsfile
// to wire the AI RCA agent into the existing CI pipeline.
//
// 1. Add the shared library declaration at the top of the existing Jenkinsfile
// 2. Add RCA_AGENT_WEBHOOK_URL to the environment block
// 3. Add the global post{} failure block at the bottom
// 4. Optionally add per-stage failure notifications (shown below)
// =============================================================================

// --- ADDITION 1: At the very top of the Jenkinsfile (before pipeline {}) ----
// @Library('your-shared-library@main') _

// --- ADDITION 2: Inside the environment {} block ----------------------------
// RCA_AGENT_WEBHOOK_URL = credentials('rca-agent-webhook-url')
//   ^ Add this Jenkins credential with the value from: terraform output jenkins_webhook_url

// --- ADDITION 3: Global post{} block — add this before the closing } of pipeline {}
/*
    post {
        failure {
            script {
                // Build a list of failed stages for the RCA payload
                def failedStages = currentBuild.changeSets
                    .collect { it.items }
                    .flatten()
                    .collect { it.commitId }
                    .join(', ')

                // Notify RCA agent
                try {
                    def consoleLogs = currentBuild.rawBuild.getLog(300).join('\n')
                        .replaceAll(/\033\[[0-9;]*m/, '')

                    def payload = [
                        source : "jenkins",
                        payload: [
                            jobName       : env.JOB_NAME,
                            buildNumber   : env.BUILD_NUMBER,
                            buildUrl      : env.BUILD_URL,
                            result        : currentBuild.currentResult,
                            stageName     : "Pipeline",
                            branch        : env.GIT_BRANCH_SAFE ?: "unknown",
                            gitSha        : env.GIT_SHA ?: "",
                            environment   : env.ENVIRONMENT ?: "prod",
                            projectName   : env.PROJECT_NAME,
                            releaseVersion: env.RELEASE_VERSION ?: "",
                            consoleLogs   : consoleLogs,
                        ]
                    ]

                    httpRequest(
                        url             : env.RCA_AGENT_WEBHOOK_URL,
                        httpMode        : 'POST',
                        contentType     : 'APPLICATION_JSON',
                        requestBody     : groovy.json.JsonOutput.toJson(payload),
                        timeout         : 30,
                        validResponseCodes: '200:299',
                        quiet           : true,
                    )
                    echo "✅ AI RCA agent notified — Jira ticket will be created automatically"
                } catch (Exception e) {
                    echo "⚠️  RCA agent notification failed (non-fatal): ${e.message}"
                }
            }
        }

        // Also post success to close any open L3 tickets (optional)
        success {
            echo "✅ Pipeline succeeded — no RCA required."
        }
    }
*/

// =============================================================================
// STANDALONE VERSION — Use this as a complete Jenkinsfile that wraps the
// existing pipeline with RCA agent integration, keeping the original unchanged.
// Drop this into 04-Jenkins/ci-pipeline/ alongside the existing Jenkinsfile.
// =============================================================================

// This snippet is documentation — the actual integration is in the shared
// library step at: 08-AI-RCA-Agent/jenkins/notify-rca-agent.groovy
//
// To add RCA to your EXISTING Jenkinsfile without touching it, configure
// a Jenkins Multi-Branch Pipeline with a "Post Build Actions" webhook call
// pointing to: terraform output jenkins_webhook_url
//
// Jenkins HTTP Request Plugin configuration:
//   URL:          <terraform output jenkins_webhook_url>
//   HTTP Method:  POST
//   Content-Type: application/json
//   Request Body: See payload format in alert_parser.py::JenkinsParser
