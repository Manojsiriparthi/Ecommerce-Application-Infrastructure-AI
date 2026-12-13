/**
 * notifyRcaAgent.groovy — Jenkins Shared Library Step
 * =====================================================
 * Sends a failure event to the AI RCA agent webhook on pipeline failure.
 *
 * Usage in Jenkinsfile post{} block:
 *
 *   @Library('your-shared-library') _
 *   ...
 *   post {
 *     failure {
 *       notifyRcaAgent(
 *         webhookUrl: env.RCA_AGENT_WEBHOOK_URL,   // from Jenkins global env or credentials
 *         environment: env.ENVIRONMENT,
 *         stageName: env.FAILED_STAGE ?: 'unknown'
 *       )
 *     }
 *   }
 *
 * OR — call it inline at the end of a failed stage:
 *
 *   stage('Docker Build') {
 *     steps { ... }
 *     post {
 *       failure {
 *         notifyRcaAgent(webhookUrl: env.RCA_AGENT_WEBHOOK_URL, stageName: 'Docker Build')
 *       }
 *     }
 *   }
 *
 * Parameters:
 *   webhookUrl   — Full URL of the RCA agent Jenkins webhook endpoint (required)
 *   environment  — prod | staging | dev (default: env.ENVIRONMENT or 'unknown')
 *   stageName    — The stage that failed (default: 'unknown')
 *   logLines     — Number of console log lines to send (default: 200)
 */

def call(Map config = [:]) {

    def webhookUrl  = config.webhookUrl  ?: env.RCA_AGENT_WEBHOOK_URL
    def environment = config.environment ?: (env.ENVIRONMENT ?: 'unknown')
    def stageName   = config.stageName   ?: 'unknown'
    def logLines    = config.logLines    ?: 200

    if (!webhookUrl) {
        echo "⚠️  RCA Agent: webhookUrl not configured — skipping RCA notification"
        return
    }

    echo "🤖 RCA Agent: Sending failure event to AI RCA agent..."

    // Capture the last N lines of the build log
    def consoleLogs = ""
    try {
        def rawLog = currentBuild.rawBuild.getLog(logLines).join("\n")
        // Strip ANSI escape codes to keep the payload clean
        consoleLogs = rawLog.replaceAll(/\033\[[0-9;]*m/, "")
    } catch (Exception e) {
        consoleLogs = "Failed to capture console logs: ${e.message}"
    }

    def services = []
    try {
        def servicesFile = readFile('/tmp/services.txt').trim()
        services = servicesFile.split('\n').collect { it.trim() }.findAll { it }
    } catch (Exception e) {
        services = [env.JOB_NAME ?: "unknown"]
    }

    def payload = [
        source    : "jenkins",
        payload   : [
            jobName     : env.JOB_NAME,
            buildNumber : env.BUILD_NUMBER,
            buildUrl    : env.BUILD_URL,
            result      : currentBuild.currentResult ?: "FAILURE",
            stageName   : stageName,
            branch      : env.GIT_BRANCH_SAFE ?: env.BRANCH_NAME ?: "unknown",
            gitSha      : env.GIT_SHA ?: "",
            environment : environment,
            services    : services,
            consoleLogs : consoleLogs,
            releaseVersion: env.RELEASE_VERSION ?: "",
            projectName : env.PROJECT_NAME ?: env.JOB_NAME,
        ]
    ]

    def payloadJson = groovy.json.JsonOutput.toJson(payload)

    try {
        def response = httpRequest(
            url             : webhookUrl,
            httpMode        : 'POST',
            contentType     : 'APPLICATION_JSON',
            requestBody     : payloadJson,
            timeout         : 30,
            validResponseCodes: '200:299',
            quiet           : true,
        )
        echo "✅ RCA Agent notified successfully (HTTP ${response.status})"
    } catch (Exception e) {
        // Non-fatal — never fail the pipeline due to RCA notification issues
        echo "⚠️  RCA Agent notification failed (non-fatal): ${e.message}"
    }
}
