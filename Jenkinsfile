// BankApp CI/CD pipeline.
//
//  Checkout -> Secret scan (gitleaks) -> Set version -> Build and test (JaCoCo)
//  -> OWASP Dependency-Check
//  -> SonarQube + quality gate
//  -> Publish jar to Nexus -> Build image (Ansible) -> Deploy to stage (Ansible)
//  -> Smoke test stage -> OWASP ZAP scan of stage -> Approval
//  -> Deploy to prod (Ansible) -> Check prod
//
// Jenkins builds and tests the code. Everything that touches a server (building
// the image, deploying) is done by Ansible on the Ansible server, started
// through SSM Run Command by ci/run-on-ansible.sh. Jenkins has no SSH keys.
//
// Set on the Jenkins server by Terraform: NEXUS_URL, SONAR_URL, ANSIBLE_INSTANCE_ID.
// Jenkins credentials:
//   nexus-cred   Username with password: the Nexus "jenkins" user
//   sonar-token  Secret text: a SonarQube analysis token

pipeline {
  agent any

  triggers {
    // Check GitHub for new commits every 5 minutes.
    pollSCM('H/5 * * * *')
  }

  options {
    timestamps()
    disableConcurrentBuilds()
    buildDiscarder(logRotator(numToKeepStr: '20'))
    timeout(time: 90, unit: 'MINUTES')
  }

  environment {
    JAVA_HOME     = '/usr/lib/jvm/java-17-openjdk'
    APP_VERSION   = "1.0.${BUILD_NUMBER}"
    MVN           = 'mvn -B -s ci/settings.xml'
    STAGE_APP_URL = 'https://stage.elidevops.xyz'
    PROD_APP_URL  = 'https://bankapp.elidevops.xyz'
  }

  stages {
    stage('Secret scan') {
      steps {
        // Scans the whole Git history for committed secrets (passwords, keys,
        // tokens) with gitleaks. Runs first: if a secret is found, nothing is
        // built or published. Findings are redacted in the log.
        sh 'gitleaks git . --redact --verbose --report-format json --report-path gitleaks-report.json'
      }
      post {
        always {
          archiveArtifacts allowEmptyArchive: true, artifacts: 'gitleaks-report.json'
        }
      }
    }

    stage('Set version') {
      steps {
        // Every build gets its own version, e.g. 1.0.12. Nexus does not allow
        // a version to be uploaded twice, so a release can never be overwritten.
        sh '$MVN versions:set -DnewVersion=$APP_VERSION -DgenerateBackupPoms=false'
        echo "Building version ${APP_VERSION} from commit ${GIT_COMMIT}"
      }
    }

    stage('Build and test') {
      steps {
        // Compiles, runs the unit tests and writes the JaCoCo coverage report.
        // The build fails if coverage of the service package is below 80%.
        sh '$MVN clean verify'
      }
      post {
        always {
          junit allowEmptyResults: true, testResults: 'target/surefire-reports/*.xml'
          archiveArtifacts allowEmptyArchive: true, artifacts: 'target/site/jacoco/**'
        }
      }
    }

    stage('OWASP Dependency-Check') {
      environment {
        // The first run downloads the full NVD database (about 450,000
        // records). The default Maven heap ran out of memory doing that.
        // 1.5 GB fits the Jenkins server (3.5 GB total, no swap).
        MAVEN_OPTS = '-Xmx1536m'
      }
      steps {
        // Checks every library in pom.xml against the NVD vulnerability
        // database. The build fails on any vulnerability with a CVSS score of
        // 7 or more (set in pom.xml), unless it is an approved exception in
        // security/dependency-check-suppressions.xml.
        withCredentials([string(credentialsId: 'nvd-api-key', variable: 'NVD_API_KEY')]) {
          sh '$MVN dependency-check:check -Dnvd.api.key=$NVD_API_KEY'
        }
      }
      post {
        always {
          archiveArtifacts allowEmptyArchive: true, artifacts: 'target/dependency-check-report.*'
        }
      }
    }

    stage('SonarQube analysis and quality gate') {
       environment {
        // SonarQube 13 needs the scanner to run on Java 21. The app is still
        // compiled with Java 17 in "Build and test"; this only changes the
        // Java that runs the analysis.
        JAVA_HOME = '/usr/lib/jvm/jre-21-openjdk'
      }
      steps {
        // Sends the code and coverage to SonarQube and waits for the quality
        // gate. The build fails if the gate fails.
        withCredentials([string(credentialsId: 'sonar-token', variable: 'SONAR_TOKEN')]) {
          sh '''
            $MVN sonar:sonar \
              -Dsonar.host.url=$SONAR_URL \
              -Dsonar.token=$SONAR_TOKEN \
              -Dsonar.qualitygate.wait=true \
              -Dsonar.qualitygate.timeout=300
          '''
        }
      }
    }

    stage('Publish jar to Nexus') {
      steps {
        // The tests already ran above, so they are skipped here.
        withCredentials([usernamePassword(credentialsId: 'nexus-cred', usernameVariable: 'NX_USER', passwordVariable: 'NX_PASS')]) {
          sh '$MVN deploy -DskipTests -Djacoco.skip=true -Dnexus.url=$NEXUS_URL'
        }
      }
    }

    stage('Build image') {
      steps {
        // Ansible downloads this jar from Nexus, builds the image with the
        // Dockerfile from this same commit, and pushes it to the Nexus registry.
        sh 'bash ci/run-on-ansible.sh "ansible-playbook ansible/build-image.yml -e app_version=$APP_VERSION -e git_commit=$GIT_COMMIT"'
      }
    }

    stage('Deploy to stage') {
      steps {
        sh 'bash ci/run-on-ansible.sh "ansible-playbook ansible/deploy-app.yml -e target=stage -e app_version=$APP_VERSION"'
      }
    }

    stage('Smoke test stage') {
      steps {
        // Checks stage through its public URL: health, then creates a test
        // customer and account and makes a deposit.
        sh 'SMOKE_ALLOWED_STAGE_URL=$STAGE_APP_URL python3 scripts/smoke_test.py'
      }
      post {
        always {
          junit allowEmptyResults: true, testResults: 'smoke-test-results.xml'
        }
      }
    }

    stage('OWASP ZAP scan of stage') {
      steps {
        // ZAP baseline scan: visits the stage site like an attacker would and
        // reports security issues such as missing headers or unsafe cookies.
        // Runs on the Ansible server, which has Docker. -I reports warnings
        // without failing the build; failures still fail it.
        sh 'bash ci/run-on-ansible.sh "docker run --rm ghcr.io/zaproxy/zaproxy:stable zap-baseline.py -t $STAGE_APP_URL -I"'
      }
    }

    stage('Approve prod') {
      steps {
        // A person must approve before prod. If nobody does within 30
        // minutes, the build stops and prod is not touched.
        timeout(time: 30, unit: 'MINUTES') {
          input message: "Deploy version ${APP_VERSION} to prod?", ok: 'Deploy'
        }
      }
    }

    stage('Deploy to prod') {
      steps {
        // The same image that passed on stage.
        sh 'bash ci/run-on-ansible.sh "ansible-playbook ansible/deploy-app.yml -e target=prod -e app_version=$APP_VERSION"'
      }
    }

    stage('Check prod') {
      steps {
        // Checks prod through the load balancer, the way customers reach it.
        sh 'curl -fsS --retry 6 --retry-delay 10 --retry-all-errors $PROD_APP_URL/actuator/health'
      }
    }
  }

  post {
    success {
      echo "Version ${APP_VERSION} is live on ${PROD_APP_URL}"
    }
    failure {
      echo "Build failed. Nothing after the failed stage was run, so prod is unchanged."
    }
    cleanup {
      deleteDir()
    }
  }
}