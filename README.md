# node-bump
checks the ability of a web application to upgrade to the next version of node.js

## requirements

- digitalocean account/doctl command line tool
- netlify api key
- vercel access token

## instructions
copy repo/script
` export NETLIFY_API_KEY="your_api_key"`
modify vars at the top of the script as needed.
`chmod +x check_sites.sh`
`./check_sites.sh`

## TODO

add vercel to process
