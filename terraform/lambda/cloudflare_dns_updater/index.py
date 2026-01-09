import os
import json
import boto3
import urllib.request
import urllib.error

# Initialize clients (SSM only, no ServiceDiscovery)
ssm = boto3.client('ssm')

def get_ssm_param(name):
    # Fetch decrypted parameter
    resp = ssm.get_parameter(Name=name, WithDecryption=True)
    return resp['Parameter']['Value']

def call_cloudflare(method, url, token, data=None):
    headers = {
        "Authorization": f"Bearer {token}",
        "Content-Type": "application/json"
    }
    req = urllib.request.Request(url, method=method, headers=headers)
    if data:
        req.data = json.dumps(data).encode('utf-8')
    
    try:
        with urllib.request.urlopen(req) as response:
            return json.loads(response.read().decode())
    except urllib.error.HTTPError as e:
        print(f"Cloudflare API Error: {e.code} {e.reason}")
        try:
            print(e.read().decode())
        except:
            pass
        return None
    except Exception as e:
        print(f"Request failed: {e}")
        return None

def find_ipv6_in_attachments(attachments):
    """
    Parses ECS attachments to find the public IPv6 address.
    Event structure for awsvpc network interface:
    {
      "type": "eni",
      "details": [
        {"name": "ipv6Address", "value": "2001:db8:..."}
      ]
    }
    """
    if not attachments:
        return None
        
    for attach in attachments:
        if attach.get('type') == 'eni':
            details = attach.get('details', [])
            for d in details:
                if d.get('name') == 'ipv6Address':
                    return d.get('value')
    return None

def parse_task_arn(task_arn):
    """
    Extracts cluster name and task ID from ECS task ARN.
    ARN format: arn:aws:ecs:region:account:task/CLUSTER_NAME/TASK_ID
    Returns: (cluster_name, task_id, task_identifier)
    """
    arn_parts = task_arn.split('/') if task_arn else []
    cluster_name = arn_parts[-2] if len(arn_parts) >= 2 else 'unknown'
    task_id = arn_parts[-1] if arn_parts else 'unknown'
    task_identifier = f"{cluster_name}/{task_id}"
    return cluster_name, task_id, task_identifier

def handler(event, context):
    print(f"Received event: {json.dumps(event)}")
    
    detail = event.get('detail', {})
    last_status = detail.get('lastStatus')
    group = detail.get('group') # e.g. "service:lb"
    task_arn = detail.get('taskArn')
    
    if not group or not task_arn:
        print("Ignored: Missing group or taskArn")
        return

    # Configuration from Env
    cf_token_param = os.environ.get('CF_TOKEN_PARAM')
    cf_zone_id_param = os.environ.get('CF_ZONE_ID_PARAM')
    domain_name = os.environ.get('DOMAIN_NAME')
    
    # Fetch Secrets
    try:
        cf_token = get_ssm_param(cf_token_param)
        cf_zone_id = get_ssm_param(cf_zone_id_param)
    except Exception as e:
        print(f"Failed to fetch SSM params: {e}")
        return
    
    # Check status
    if last_status == 'RUNNING':
        # Extract IPv6 directly from event attachments
        ipv6 = find_ipv6_in_attachments(detail.get('attachments', []))
        
        if ipv6:
            # Extract cluster name and task ID from ARN
            cluster_name, task_id, task_identifier = parse_task_arn(task_arn)
            print(f"Found IPv6: {ipv6}. Creating Cloudflare record for {task_identifier}")
            
            url = f"https://api.cloudflare.com/client/v4/zones/{cf_zone_id}/dns_records"
            
            # Tag record with cluster name and task ID (under 100 char limit)
            data = {
                "type": "AAAA",
                "name": domain_name,
                "content": ipv6,
                "ttl": 60,
                "proxied": True,
                "comment": task_identifier
            }
            res = call_cloudflare("POST", url, cf_token, data)
            print(f"Cloudflare Create Response: {res}")
        else:
            print("No IPv6 address found in event attachments.")

    elif last_status == 'STOPPED':
        # Extract cluster name and task ID from ARN
        cluster_name, task_id, task_identifier = parse_task_arn(task_arn)
        print(f"Task STOPPED. Deleting DNS record for {task_identifier}")
        
        # Query Cloudflare for records with this task identifier in comment and matching domain
        list_url = f"https://api.cloudflare.com/client/v4/zones/{cf_zone_id}/dns_records"
        params = f"?name={domain_name}&comment.contains={task_identifier}"
        
        res = call_cloudflare("GET", list_url + params, cf_token)
        
        if res and res.get('success') and res.get('result'):
            records = res['result']
            print(f"Found {len(records)} record(s) to delete")
            
            for record in records:
                record_id = record['id']
                # Safety Check: Double check the comment locally
                if task_identifier not in record.get('comment', ''):
                    print(f"Filter for comment contains {task_identifier} found cf record {record_id} not related to {task_identifier}. This should point to cf filter logic change")
                    continue
                delete_url = f"{list_url}/{record_id}"
                del_res = call_cloudflare("DELETE", delete_url, cf_token)
                print(f"Deleted record {record_id}: {del_res}")
        else:
            print(f"No matching records found or API error: {res}")
