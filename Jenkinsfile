pipeline {
    agent any

    parameters {
        choice(name: 'ACTION', choices: ['apply', 'destroy'], description: '실행할 Terraform 작업 선택')
    }

    environment {
        AWS_DEFAULT_REGION = 'ap-northeast-2'
    }

    stages {
        stage('1. 변수 파일(tfvars) 주입') {
            steps {
                dir('terraform') {
                    withCredentials([file(credentialsId: 'hotel-tfvars', variable: 'TFVARS_FILE')]) {
                        sh 'cp "$TFVARS_FILE" terraform.tfvars'
                    }
                }
            }
        }

        stage('2. Terraform 초기화 및 검증') {
            steps {
                dir('terraform') {
                    sh 'terraform init'
                    withCredentials([
                        string(credentialsId: 'aws-access-key', variable: 'AWS_ACCESS_KEY_ID'),
                        string(credentialsId: 'aws-secret-key', variable: 'AWS_SECRET_ACCESS_KEY')
                    ]) {
                        sh 'terraform plan'
                    }
                }
            }
        }

        stage('3. AWS 인프라 배포 또는 삭제') {
            steps {
                dir('terraform') {
                    withCredentials([
                        string(credentialsId: 'aws-access-key', variable: 'AWS_ACCESS_KEY_ID'),
                        string(credentialsId: 'aws-secret-key', variable: 'AWS_SECRET_ACCESS_KEY')
                    ]) {
                        sh "terraform ${params.ACTION} -auto-approve"
                    }
                }
            }
        }
    }

    post {
        always {
            dir('terraform') {
                sh 'rm -f terraform.tfvars'
            }
        }
    }
}
